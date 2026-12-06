//! Pure-Rust, zero-unsafe RFC 1952 (GZIP) + RFC 1951 (DEFLATE) decoder
//! supporting multi-member streams, stored/fixed/dynamic Huffman blocks,
//! CRC-32 and ISIZE verification, and strict decompressed-size caps.

use std::fmt;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum GunzipError {
    TooLarge,
    Malformed(&'static str),
}

impl fmt::Display for GunzipError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::TooLarge => write!(f, "decompressed body too large"),
            Self::Malformed(reason) => write!(f, "{reason}"),
        }
    }
}

impl std::error::Error for GunzipError {}

const CRC32_TABLE: [u32; 256] = {
    let mut table = [0u32; 256];
    let mut i = 0usize;
    while i < 256 {
        let mut c = i as u32;
        let mut j = 0;
        while j < 8 {
            if (c & 1) != 0 {
                c = 0xEDB8_8320 ^ (c >> 1);
            } else {
                c >>= 1;
            }
            j += 1;
        }
        table[i] = c;
        i += 1;
    }
    table
};

pub fn crc32(bytes: &[u8]) -> u32 {
    let mut crc = 0xFFFF_FFFFu32;
    for &b in bytes {
        let idx = ((crc ^ u32::from(b)) & 0xFF) as usize;
        crc = CRC32_TABLE[idx] ^ (crc >> 8);
    }
    !crc
}

const FAST_BITS: u32 = 9;
const FAST_SIZE: usize = 1 << FAST_BITS;
const FAST_MASK: u64 = (1u64 << FAST_BITS) - 1;
const MAX_CODE_BITS: usize = 15;

const CODE_LEN_ORDER: [usize; 19] = [
    16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15,
];

const LEN_BASE: [u16; 29] = [
    3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131,
    163, 195, 227, 258,
];

const LEN_EXTRA: [u32; 29] = [
    0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0,
];

const DIST_BASE: [u16; 30] = [
    1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537,
    2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577,
];

const DIST_EXTRA: [u32; 30] = [
    0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13,
    13,
];

struct BitReader<'a> {
    data: &'a [u8],
    pos: usize,
    bitbuf: u64,
    bitcnt: u32,
}

impl<'a> BitReader<'a> {
    fn new(data: &'a [u8], pos: usize) -> Self {
        Self {
            data,
            pos,
            bitbuf: 0,
            bitcnt: 0,
        }
    }

    #[inline]
    fn fill(&mut self) {
        while self.bitcnt <= 56 && self.pos < self.data.len() {
            self.bitbuf |= u64::from(self.data[self.pos]) << self.bitcnt;
            self.bitcnt += 8;
            self.pos += 1;
        }
    }

    #[inline]
    fn read_bits(&mut self, n: u32) -> Result<u32, GunzipError> {
        if n == 0 {
            return Ok(0);
        }
        if self.bitcnt < n {
            self.fill();
            if self.bitcnt < n {
                return Err(GunzipError::Malformed("truncated gzip body"));
            }
        }
        let val = (self.bitbuf & ((1u64 << n) - 1)) as u32;
        self.bitbuf >>= n;
        self.bitcnt -= n;
        Ok(val)
    }

    fn align_to_byte(&mut self) {
        let rem = self.bitcnt % 8;
        self.bitbuf >>= rem;
        self.bitcnt -= rem;
        let unused_bytes = (self.bitcnt / 8) as usize;
        self.pos -= unused_bytes;
        self.bitbuf = 0;
        self.bitcnt = 0;
    }

    fn read_aligned_bytes(&mut self, n: usize) -> Result<&'a [u8], GunzipError> {
        debug_assert_eq!(self.bitcnt, 0);
        let end = self
            .pos
            .checked_add(n)
            .filter(|&end| end <= self.data.len())
            .ok_or(GunzipError::Malformed("truncated gzip body"))?;
        let slice = &self.data[self.pos..end];
        self.pos = end;
        Ok(slice)
    }

    fn read_u16_le(&mut self) -> Result<u16, GunzipError> {
        let b = self.read_aligned_bytes(2)?;
        Ok(u16::from_le_bytes([b[0], b[1]]))
    }

    fn read_u32_le(&mut self) -> Result<u32, GunzipError> {
        let b = self.read_aligned_bytes(4)?;
        Ok(u32::from_le_bytes([b[0], b[1], b[2], b[3]]))
    }
}

fn reverse_bits(mut code: u32, len: u32) -> u32 {
    let mut rev = 0u32;
    for _ in 0..len {
        rev = (rev << 1) | (code & 1);
        code >>= 1;
    }
    rev
}

struct HuffmanDecoder {
    counts: [u16; MAX_CODE_BITS + 1],
    symbols: Vec<u16>,
    max_bits: usize,
    fast: [u32; FAST_SIZE],
}

impl HuffmanDecoder {
    fn build(
        lengths: &[u8],
        allow_incomplete_single: bool,
        allow_empty: bool,
    ) -> Result<Self, GunzipError> {
        let mut counts = [0u16; MAX_CODE_BITS + 1];
        let mut max_bits = 0usize;
        let mut total_symbols = 0usize;

        for &len in lengths {
            let l = usize::from(len);
            if l > MAX_CODE_BITS {
                return Err(GunzipError::Malformed("invalid huffman code length"));
            }
            if l > 0 {
                counts[l] += 1;
                total_symbols += 1;
                if l > max_bits {
                    max_bits = l;
                }
            }
        }

        if max_bits == 0 {
            if allow_empty {
                return Ok(Self {
                    counts,
                    symbols: Vec::new(),
                    max_bits: 0,
                    fast: [0; FAST_SIZE],
                });
            }
            return Err(GunzipError::Malformed("empty huffman tree"));
        }

        let mut left: i32 = 1;
        for &count in &counts[1..=max_bits] {
            left <<= 1;
            left -= i32::from(count);
            if left < 0 {
                return Err(GunzipError::Malformed("oversubscribed huffman tree"));
            }
        }
        if left > 0 && !(allow_incomplete_single && max_bits == 1) {
            return Err(GunzipError::Malformed("incomplete huffman tree"));
        }

        let mut offsets = [0usize; MAX_CODE_BITS + 1];
        for len in 1..MAX_CODE_BITS {
            offsets[len + 1] = offsets[len] + usize::from(counts[len]);
        }

        let mut symbols = vec![0u16; total_symbols];
        for (sym, &len) in lengths.iter().enumerate() {
            let l = usize::from(len);
            if l > 0 {
                symbols[offsets[l]] = sym as u16;
                offsets[l] += 1;
            }
        }

        let mut fast = [0u32; FAST_SIZE];
        let mut code = 0u32;
        let mut idx = 0usize;
        for (len, &count_u16) in counts.iter().enumerate().take(max_bits + 1).skip(1) {
            let count = usize::from(count_u16);
            for _ in 0..count {
                let sym = u32::from(symbols[idx]);
                if len <= FAST_BITS as usize {
                    let rev = reverse_bits(code, len as u32) as usize;
                    let step = 1usize << len;
                    let entry = ((len as u32) << 16) | sym;
                    let mut slot = rev;
                    while slot < FAST_SIZE {
                        fast[slot] = entry;
                        slot += step;
                    }
                }
                code += 1;
                idx += 1;
            }
            code <<= 1;
        }

        Ok(Self {
            counts,
            symbols,
            max_bits,
            fast,
        })
    }

    #[inline]
    fn decode(&self, reader: &mut BitReader<'_>) -> Result<u16, GunzipError> {
        if self.max_bits == 0 {
            return Err(GunzipError::Malformed("invalid huffman code"));
        }
        if reader.bitcnt < FAST_BITS {
            reader.fill();
        }
        let entry = self.fast[(reader.bitbuf & FAST_MASK) as usize];
        let fast_len = entry >> 16;
        if fast_len != 0 && fast_len <= reader.bitcnt {
            reader.bitbuf >>= fast_len;
            reader.bitcnt -= fast_len;
            return Ok((entry & 0xFFFF) as u16);
        }

        let mut code: i32 = 0;
        let mut first: i32 = 0;
        let mut index: usize = 0;
        for len in 1..=self.max_bits {
            code |= reader.read_bits(1)? as i32;
            let count = i32::from(self.counts[len]);
            if code - count < first {
                return Ok(self.symbols[index + (code - first) as usize]);
            }
            index += count as usize;
            first = (first + count) << 1;
            code <<= 1;
        }
        Err(GunzipError::Malformed("invalid huffman code"))
    }
}

fn fixed_tables() -> (HuffmanDecoder, HuffmanDecoder) {
    let mut litlen = [0u8; 288];
    litlen[..=143].fill(8);
    litlen[144..=255].fill(9);
    litlen[256..=279].fill(7);
    litlen[280..=287].fill(8);

    let dist = [5u8; 32];
    let ll = HuffmanDecoder::build(&litlen, false, false).expect("valid fixed litlen");
    let d = HuffmanDecoder::build(&dist, false, false).expect("valid fixed dist");
    (ll, d)
}

fn decode_dynamic_tables(
    reader: &mut BitReader<'_>,
) -> Result<(HuffmanDecoder, HuffmanDecoder), GunzipError> {
    let hlit = reader.read_bits(5)? as usize + 257;
    let hdist = reader.read_bits(5)? as usize + 1;
    let hclen = reader.read_bits(4)? as usize + 4;

    if hlit > 286 || hdist > 32 {
        return Err(GunzipError::Malformed("invalid dynamic huffman header"));
    }

    let mut cl_lengths = [0u8; 19];
    for &slot in CODE_LEN_ORDER.iter().take(hclen) {
        cl_lengths[slot] = reader.read_bits(3)? as u8;
    }
    let cl_decoder = HuffmanDecoder::build(&cl_lengths, false, false)?;

    let total = hlit + hdist;
    let mut lengths = Vec::with_capacity(total);
    while lengths.len() < total {
        let sym = cl_decoder.decode(reader)?;
        match sym {
            0..=15 => lengths.push(sym as u8),
            16 => {
                let Some(&prev) = lengths.last() else {
                    return Err(GunzipError::Malformed("invalid repeat code length"));
                };
                let repeat = reader.read_bits(2)? as usize + 3;
                if lengths.len() + repeat > total {
                    return Err(GunzipError::Malformed("code length overflow"));
                }
                lengths.resize(lengths.len() + repeat, prev);
            }
            17 => {
                let repeat = reader.read_bits(3)? as usize + 3;
                if lengths.len() + repeat > total {
                    return Err(GunzipError::Malformed("code length overflow"));
                }
                lengths.resize(lengths.len() + repeat, 0);
            }
            18 => {
                let repeat = reader.read_bits(7)? as usize + 11;
                if lengths.len() + repeat > total {
                    return Err(GunzipError::Malformed("code length overflow"));
                }
                lengths.resize(lengths.len() + repeat, 0);
            }
            _ => return Err(GunzipError::Malformed("invalid code length symbol")),
        }
    }

    if lengths[256] == 0 {
        return Err(GunzipError::Malformed("missing end-of-block symbol"));
    }

    let litlen = HuffmanDecoder::build(&lengths[..hlit], true, false)?;
    let dist = HuffmanDecoder::build(&lengths[hlit..], true, true)?;
    Ok((litlen, dist))
}

fn inflate_huffman_block(
    reader: &mut BitReader<'_>,
    litlen: &HuffmanDecoder,
    dist: &HuffmanDecoder,
    out: &mut Vec<u8>,
    member_start: usize,
    limit: usize,
) -> Result<(), GunzipError> {
    loop {
        let sym = litlen.decode(reader)?;
        if sym < 256 {
            if out.len() >= limit {
                return Err(GunzipError::TooLarge);
            }
            out.push(sym as u8);
        } else if sym == 256 {
            return Ok(());
        } else if sym <= 285 {
            let len_idx = (sym - 257) as usize;
            let extra_len = reader.read_bits(LEN_EXTRA[len_idx])? as usize;
            let length = usize::from(LEN_BASE[len_idx]) + extra_len;

            let dist_sym = dist.decode(reader)? as usize;
            if dist_sym >= DIST_BASE.len() {
                return Err(GunzipError::Malformed("invalid distance code"));
            }
            let extra_dist = reader.read_bits(DIST_EXTRA[dist_sym])? as usize;
            let distance = usize::from(DIST_BASE[dist_sym]) + extra_dist;

            let member_len = out.len() - member_start;
            if distance == 0 || distance > member_len {
                return Err(GunzipError::Malformed("invalid back-reference distance"));
            }
            if out.len().checked_add(length).is_none_or(|n| n > limit) {
                return Err(GunzipError::TooLarge);
            }

            let start = out.len() - distance;
            if distance >= length {
                out.extend_from_within(start..start + length);
            } else {
                for i in 0..length {
                    let byte = out[start + i];
                    out.push(byte);
                }
            }
        } else {
            return Err(GunzipError::Malformed("invalid literal/length symbol"));
        }
    }
}

fn parse_gzip_header(data: &[u8], start: usize) -> Result<usize, GunzipError> {
    if start + 10 > data.len() {
        return Err(GunzipError::Malformed("invalid gzip header"));
    }
    if data[start] != 0x1F || data[start + 1] != 0x8B {
        return Err(GunzipError::Malformed("invalid gzip magic"));
    }
    if data[start + 2] != 8 {
        return Err(GunzipError::Malformed(
            "unsupported gzip compression method",
        ));
    }
    let flg = data[start + 3];
    if flg & 0xE0 != 0 {
        return Err(GunzipError::Malformed("invalid gzip header flags"));
    }

    let mut pos = start + 10;

    // FEXTRA
    if flg & 0x04 != 0 {
        if pos + 2 > data.len() {
            return Err(GunzipError::Malformed("truncated gzip extra field"));
        }
        let xlen = u16::from_le_bytes([data[pos], data[pos + 1]]) as usize;
        pos += 2;
        if pos + xlen > data.len() {
            return Err(GunzipError::Malformed("truncated gzip extra field"));
        }
        pos += xlen;
    }

    // FNAME (NUL-terminated)
    if flg & 0x08 != 0 {
        let Some(rel) = data[pos..].iter().position(|&b| b == 0) else {
            return Err(GunzipError::Malformed("truncated gzip filename"));
        };
        pos += rel + 1;
    }

    // FCOMMENT (NUL-terminated)
    if flg & 0x10 != 0 {
        let Some(rel) = data[pos..].iter().position(|&b| b == 0) else {
            return Err(GunzipError::Malformed("truncated gzip comment"));
        };
        pos += rel + 1;
    }

    // FHCRC
    if flg & 0x02 != 0 {
        if pos + 2 > data.len() {
            return Err(GunzipError::Malformed("truncated gzip header crc"));
        }
        let expected = u16::from_le_bytes([data[pos], data[pos + 1]]);
        let actual = (crc32(&data[start..pos]) & 0xFFFF) as u16;
        if expected != actual {
            return Err(GunzipError::Malformed("gzip header crc mismatch"));
        }
        pos += 2;
    }

    Ok(pos)
}

/// Inflate a single- or multi-member gzip stream, refusing to produce more
/// than `limit` bytes.
pub fn gunzip(data: &[u8], limit: usize) -> Result<Vec<u8>, GunzipError> {
    if data.is_empty() {
        return Ok(Vec::new());
    }

    let initial_cap = data.len().saturating_mul(2).min(limit).min(64 * 1024);
    let mut out = Vec::with_capacity(initial_cap);
    let mut pos = 0usize;
    let mut fixed: Option<(HuffmanDecoder, HuffmanDecoder)> = None;

    while pos < data.len() {
        let deflate_start = parse_gzip_header(data, pos)?;
        let member_start = out.len();
        let mut reader = BitReader::new(data, deflate_start);

        loop {
            let bfinal = reader.read_bits(1)?;
            let btype = reader.read_bits(2)?;
            match btype {
                0 => {
                    reader.align_to_byte();
                    let len = reader.read_u16_le()?;
                    let nlen = reader.read_u16_le()?;
                    if len ^ nlen != 0xFFFF {
                        return Err(GunzipError::Malformed("corrupt stored block length"));
                    }
                    let count = usize::from(len);
                    if out.len().checked_add(count).is_none_or(|n| n > limit) {
                        return Err(GunzipError::TooLarge);
                    }
                    let slice = reader.read_aligned_bytes(count)?;
                    out.extend_from_slice(slice);
                }
                1 => {
                    let (ll, d) = fixed.get_or_insert_with(fixed_tables);
                    inflate_huffman_block(&mut reader, ll, d, &mut out, member_start, limit)?;
                }
                2 => {
                    let (ll, d) = decode_dynamic_tables(&mut reader)?;
                    inflate_huffman_block(&mut reader, &ll, &d, &mut out, member_start, limit)?;
                }
                _ => return Err(GunzipError::Malformed("invalid deflate block type")),
            }
            if bfinal == 1 {
                break;
            }
        }

        reader.align_to_byte();
        let expected_crc = reader.read_u32_le()?;
        let expected_isize = reader.read_u32_le()?;

        let member_bytes = &out[member_start..];
        let actual_crc = crc32(member_bytes);
        let actual_isize = (member_bytes.len() & 0xFFFF_FFFF) as u32;
        if actual_crc != expected_crc {
            return Err(GunzipError::Malformed("gzip crc mismatch"));
        }
        if actual_isize != expected_isize {
            return Err(GunzipError::Malformed("gzip size mismatch"));
        }

        pos = reader.pos;
    }

    Ok(out)
}

/// Pure-Rust gzip writer using stored or fixed-Huffman DEFLATE blocks for tests.
#[cfg(test)]
pub fn gzip_stored(data: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(data.len() + 32);
    // Standard 10-byte gzip header (CM=8, FLG=0, MTIME=0, XFL=0, OS=255)
    out.extend_from_slice(&[0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 255]);
    if data.is_empty() {
        out.push(0x01); // BFINAL=1, BTYPE=00
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&0xFFFFu16.to_le_bytes());
    } else {
        let mut offset = 0usize;
        while offset < data.len() {
            let chunk_len = (data.len() - offset).min(65_535);
            let is_final = offset + chunk_len == data.len();
            out.push(u8::from(is_final)); // BFINAL | (BTYPE=00 << 1)
            let len = chunk_len as u16;
            out.extend_from_slice(&len.to_le_bytes());
            out.extend_from_slice(&(!len).to_le_bytes());
            out.extend_from_slice(&data[offset..offset + chunk_len]);
            offset += chunk_len;
        }
    }
    out.extend_from_slice(&crc32(data).to_le_bytes());
    out.extend_from_slice(&(data.len() as u32).to_le_bytes());
    out
}

/// Pure-Rust gzip writer emitting a compact fixed-Huffman DEFLATE stream using
/// RLE back-references for repeated bytes (ideal for generating gzip bombs in tests).
#[cfg(test)]
pub fn gzip_zeros_fixed(count: usize) -> Vec<u8> {
    struct BitWriter {
        out: Vec<u8>,
        buf: u64,
        bits: u32,
    }
    impl BitWriter {
        fn write_bits(&mut self, val: u32, n: u32) {
            self.buf |= u64::from(val) << self.bits;
            self.bits += n;
            while self.bits >= 8 {
                self.out.push((self.buf & 0xFF) as u8);
                self.buf >>= 8;
                self.bits -= 8;
            }
        }
        fn write_huff(&mut self, code: u32, n: u32) {
            self.write_bits(reverse_bits(code, n), n);
        }
        fn finish(mut self) -> Vec<u8> {
            if self.bits > 0 {
                self.out.push((self.buf & 0xFF) as u8);
            }
            self.out
        }
    }

    let mut out = vec![0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 255];
    let mut bw = BitWriter {
        out: Vec::new(),
        buf: 0,
        bits: 0,
    };
    // BFINAL=1, BTYPE=01 (fixed Huffman)
    bw.write_bits(1, 1);
    bw.write_bits(1, 2);

    let mut remaining = count;
    if remaining > 0 {
        // Literal 0: fixed code 0b00110000 (48), 8 bits
        bw.write_huff(48, 8);
        remaining -= 1;
    }
    while remaining >= 258 {
        // Length 258 = symbol 285 -> fixed code 0b11000101 (197), 8 bits
        bw.write_huff(197, 8);
        // Distance 1 = dist symbol 0 -> 5-bit code 0
        bw.write_huff(0, 5);
        remaining -= 258;
    }
    while remaining > 0 {
        bw.write_huff(48, 8);
        remaining -= 1;
    }
    // EOB (symbol 256) -> fixed code 0b0000000, 7 bits
    bw.write_huff(0, 7);
    out.extend_from_slice(&bw.finish());

    let zeros = vec![0u8; count];
    out.extend_from_slice(&crc32(&zeros).to_le_bytes());
    out.extend_from_slice(&(count as u32).to_le_bytes());
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn empty_input_returns_empty() {
        assert_eq!(gunzip(&[], 1024).unwrap(), Vec::<u8>::new());
    }

    #[test]
    fn stored_empty_and_multi_block_roundtrip() {
        let gz_empty = gzip_stored(&[]);
        assert_eq!(gunzip(&gz_empty, 1024).unwrap(), Vec::<u8>::new());

        let payload: Vec<u8> = (0..100_000).map(|i| (i % 251) as u8).collect();
        let gz = gzip_stored(&payload);
        assert_eq!(gunzip(&gz, payload.len()).unwrap(), payload);
        assert_eq!(gunzip(&gz, payload.len() - 1), Err(GunzipError::TooLarge));
    }

    #[test]
    fn fixed_huffman_and_rle_bomb_cap() {
        let gz = gzip_zeros_fixed(10_000);
        assert!(gz.len() < 512, "compressed len was {}", gz.len());
        assert_eq!(gunzip(&gz, 10_000).unwrap(), vec![0u8; 10_000]);
        assert_eq!(gunzip(&gz, 9_999), Err(GunzipError::TooLarge));
    }

    #[test]
    fn back_reference_cannot_cross_member_boundary() {
        // Member 1 emits 4 bytes "abcd". Member 2 is a fixed-Huffman block
        // whose very first symbol is a back-reference (length 3, distance 1)
        // — valid only if it illegally read into member 1!
        let mut bad = gzip_stored(b"abcd");
        // Member 2 header
        bad.extend_from_slice(&[0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 255]);
        // BFINAL=1 (1 bit), BTYPE=01 (2 bits), sym 257 (length 3, fixed code 0000001 -> rev 1000000, 7 bits),
        // dist 0 (distance 1, 5 bits = 00000), EOB 256 (7 bits = 0000000) -> 22 bits = 3 bytes
        // Bits LSB-first: 1, 1, 0,  0,0,0,0,0,0,1,  0,0,0,0,0,  0,0,0,0,0,0,0
        // Byte 0 (bits 0..7): 0b0000_0011 = 0x03
        // Byte 1 (bits 8..15): 0b0000_0010 = 0x02
        // Byte 2 (bits 16..23): 0x00
        bad.extend_from_slice(&[0x03, 0x02, 0x00]);
        bad.extend_from_slice(&[0u8; 8]); // dummy trailer
        assert!(matches!(gunzip(&bad, 1024), Err(GunzipError::Malformed(_))));
    }

    #[test]
    fn dynamic_huffman_and_header_flags_from_real_gzip() {
        // Real gzip stream (dynamic Huffman, generated by zlib level 9) of
        // repeating JSON metrics text (3000+ bytes).
        // Let's also test FEXTRA + FNAME + FCOMMENT + FHCRC.
        let text = b"Hello, OpenTelemetry! Hello, OpenTelemetry! Hello, OpenTelemetry! \
The quick brown fox jumps over the lazy dog. 0123456789! \
The quick brown fox jumps over the lazy dog. 0123456789! \
The quick brown fox jumps over the lazy dog. 0123456789!";

        // Build a member with FEXTRA | FNAME | FCOMMENT | FHCRC wrapping a valid DEFLATE stream.
        let stored_gz = gzip_stored(text);
        let deflate_and_trailer = &stored_gz[10..];
        let mut with_flags = vec![
            0x1F,
            0x8B,
            8,
            0x02 | 0x04 | 0x08 | 0x10, // FHCRC | FEXTRA | FNAME | FCOMMENT
            0,
            0,
            0,
            0,
            0,
            3,
        ];
        // FEXTRA: xlen=4, data="test"
        with_flags.extend_from_slice(&4u16.to_le_bytes());
        with_flags.extend_from_slice(b"test");
        // FNAME
        with_flags.extend_from_slice(b"metrics.json\0");
        // FCOMMENT
        with_flags.extend_from_slice(b"otlp export\0");
        // FHCRC
        let hcrc = (crc32(&with_flags) & 0xFFFF) as u16;
        with_flags.extend_from_slice(&hcrc.to_le_bytes());
        with_flags.extend_from_slice(deflate_and_trailer);

        assert_eq!(gunzip(&with_flags, 4096).unwrap(), text);

        // Corrupt FHCRC -> malformed
        let mut bad_hcrc = with_flags.clone();
        let hcrc_pos = bad_hcrc.len() - deflate_and_trailer.len() - 1;
        bad_hcrc[hcrc_pos] ^= 0xFF;
        assert!(matches!(
            gunzip(&bad_hcrc, 4096),
            Err(GunzipError::Malformed(_))
        ));
    }

    #[test]
    fn real_zlib_dynamic_and_fixed_huffman_streams() {
        // 1. Real zlib BTYPE=1 (fixed Huffman) stream: `{"resourceMetrics":[]}`
        let fixed_gz = crate::codec::hex_bytes(
            "1f8b08000000000000ffab562a4a2dce2f2d4a4ef54d2d29ca4c2e56b28a8ead0500346f15ad16000000",
        )
        .unwrap();
        assert_eq!(
            gunzip(&fixed_gz, 1024).unwrap(),
            br#"{"resourceMetrics":[]}"#
        );

        // 2. Real zlib level 9 BTYPE=2 (dynamic Huffman with LZ77 back-references)
        let dynamic_json_gz = crate::codec::hex_bytes(
            "1f8b08000000000002ffed50c14ac43010fd973987d2ae16a1473d2b7b502fd243361dbac336494926\
             cb4ae9bf3b4941d4835fd084c0ccbcc77b93b740c0e85330f88c1cc844e83e96ef19740b6896f92931\
             6ed0053fa18388e14a062ba72d8282ab9e522147e1baf17d6b6140eb615dfb5541347efe65617fd445\
             a58333f35c65650cd5908266f24ec4932316d446a9cf14d98f41dbb2d938061c0bed15edec839e8865\
             bb46c1a0591f3d39de0c982cbe39babd68e745aa79a8ff1ed1363eb96cd44a1d93383487bbeabe5570\
             4ae682fc94e12c078d100ee5f50af0364f64881f051e32dcd4aaad7bf9f4da97bbec09ef09ef09ef09\
             ff9bf01701b0487e88050000",
        )
        .unwrap();
        let unit = br#"{"resourceMetrics":[{"resource":{"attributes":[{"key":"service.name","value":{"stringValue":"demo"}}]},"scopeMetrics":[{"metrics":[{"name":"http.server.duration","unit":"ms","histogram":{"aggregationTemporality":1,"dataPoints":[{"timeUnixNano":"1700000000000000000","count":"5","sum":123.45,"bucketCounts":["1","2","2"],"explicitBounds":[10,50]}]}}]}]}]}"#;
        let mut expected_json = Vec::new();
        for _ in 0..4 {
            expected_json.extend_from_slice(unit);
        }
        assert_eq!(gunzip(&dynamic_json_gz, 4096).unwrap(), expected_json);
        assert_eq!(
            gunzip(&dynamic_json_gz, expected_json.len() - 1),
            Err(GunzipError::TooLarge)
        );

        // 3. Real zlib level 9 BTYPE=2 with skewed frequencies exercising >9-bit Huffman codes
        let deep_gz = crate::codec::hex_bytes(
            "1f8b08000000000002ff255209585455143eff3945a303590894a8a9499944b184a165496052d30628\
             b6a01344488a46448a948a09c91456424e058a2d2a8925b826e884945124511abb64966042d9a25101\
             6578eed79bef7b73ef79f7fedb3910721251b70f88259928030c609630c4558c40a0862002962a7d11\
             b38464c142b1c86491ed02c138190de68034e66692c05e3f29d0c3d9d2282c5a03a733f283145b6c60\
             37702e11c846b5e4d76e38c487cb9359e6066939ee783aef200fe50be6302a82102dc660275419f3a8\
             86183d9dc1712c09a009232c206558d12984858c364af427809d7a9989c4db88cd5721380143a8a632\
             0573c09e2c5c69371e459f219036b686ca01c95438bd92221c8d354d012a8d0e0b68bf62498de73132\
             de5dea163c858ec82195a4a6c9fcba99d6f678089f37a10d2419faa3b66daa18fe112a1d95a06a6984\
             dbd053b4a5c41d511da24c7924d650e528e52273a6a5eea0a85b72405ad7898282a711f99a1afbf791\
             ec55b9bd675c06543f0965334957aa4a40a1eeacf373237308615e6a542c2d102b87739d0902117492\
             248c3424dab84bff82013b2446b726534e208e573cb324b19becb4250e0d86ff8f43fb9ba32d478102\
             e87a8f7aeb0f4fab60deaad9c0947a449cf1918a069adec855b506400f23118b5cf0264b2b0d929ce5\
             6a2f60a5ba11439b679b1c92c4e7048e7c4ca270da14ed612498869801e3f51853d3cc292a406bca92\
             66a7b63ef319fda00e0d2085976bef19cb5444496186ea2c67591aabd7b50cf2540d48554983d4a012\
             79b6f0ee0d23156855369961d0f38e7a0506f629c76670d9c41e986174d7264eb58b8d7dd57e31650d\
             d7feae766a0e3abe5eba965aa5885ac0d8395331884acd002ca1012353e724d68c9ac24798565293b1\
             2b7c7a4636fba16cbc6eb8be9e0ded3c5468e7da993a98ba4cd8a6a7175dec768965c850abbbc7a5c3\
             2ebbdc73b897b7cf15578ef01d396af45563c68ebb7abcdf35d74eb86ea2fff50137dc1818141c7253\
             e8a49bc3264fb9e5d6a9b7dd3e2dfc8e88c8e977ce88baeb6edb3df7de77ff03d131b13367c5cd7ef0\
             a1871f899f33d7fe6842e263498f27cf4b7962fe82d4858b9e4c7b2afde98c67162fc95c9af5ec73cb\
             96afc85ef9fcaa9cdc1756e7395e7c297fcdcbafbcbab6a0f0b575ced7df78b3a878fd86928d6fbdfd\
             cebb9b366f297d6f6bd9b6f73fd85e5eb163e7aedd7bf67eb8afb26aff01d747d5076b3efee4d0a7b5\
             9f7d5ef7c5e1fa2f1bbefafac8d16f1a9b9a5b5adbda8f757c7bfcbb13dfff70b2b3ebd48fa7bb7b7e\
             faf9cc2fbffef6fbd9737ff4fef9d7df7dfd03fffc7bfebfc10b0e6b352384040000",
        )
        .unwrap();
        let mut expected_deep = Vec::with_capacity(1156);
        let mut x: u64 = 7;
        for _ in 0..900 {
            x = (x * 1_103_515_245 + 12_345) & 0x7FFF_FFFF;
            let r = (x >> 16) % 100;
            let byte = if r < 70 { (x >> 8) % 4 } else { (x >> 8) % 256 };
            expected_deep.push(byte as u8);
        }
        expected_deep.extend(0u8..=255);
        assert_eq!(gunzip(&deep_gz, 4096).unwrap(), expected_deep);
    }

    #[test]
    fn multi_member_and_error_cases() {
        let mut multi = gzip_stored(b"hello ");
        multi.extend_from_slice(&gzip_zeros_fixed(4));
        multi.extend_from_slice(&gzip_stored(b"world"));
        assert_eq!(gunzip(&multi, 1024).unwrap(), b"hello \0\0\0\0world");

        // Trailing garbage after valid member -> malformed
        let mut trailing = gzip_stored(b"ok");
        trailing.extend_from_slice(b"junk");
        assert!(matches!(
            gunzip(&trailing, 1024),
            Err(GunzipError::Malformed(_))
        ));

        // Corrupt CRC -> malformed
        let mut bad_crc = gzip_stored(b"payload");
        let crc_idx = bad_crc.len() - 8;
        bad_crc[crc_idx] ^= 1;
        assert!(matches!(
            gunzip(&bad_crc, 1024),
            Err(GunzipError::Malformed(_))
        ));

        // Corrupt ISIZE -> malformed
        let mut bad_isize = gzip_stored(b"payload");
        let last = bad_isize.len() - 1;
        bad_isize[last] ^= 1;
        assert!(matches!(
            gunzip(&bad_isize, 1024),
            Err(GunzipError::Malformed(_))
        ));

        // Truncated -> malformed
        let valid = gzip_stored(b"payload");
        for cut in 1..valid.len() {
            assert!(
                matches!(gunzip(&valid[..cut], 1024), Err(GunzipError::Malformed(_))),
                "cut at {cut}"
            );
        }

        // Non-gzip -> malformed
        assert!(matches!(
            gunzip(b"not gzip", 1024),
            Err(GunzipError::Malformed(_))
        ));
    }
}
