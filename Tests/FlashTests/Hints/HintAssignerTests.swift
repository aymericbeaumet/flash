import CoreGraphics
import FlashCore
import Foundation
import XCTest

@testable import flash

final class HintAssignerTests: XCTestCase {
  private let alphabet: [Character] = Array("arstneio")

  func testPrefixFreeSmall() {
    check(count: 1)
    check(count: 5)
    check(count: 8)
    check(count: 26)
    check(count: 200)
    check(count: 1000)
  }

  func testUniqueLabels() {
    let labels = HintAssigner.generateLabels(count: 200, alphabet: alphabet)
    XCTAssertEqual(labels.count, 200)
    XCTAssertEqual(Set(labels).count, 200)
  }

  func testMinLengthRespected() {
    let labels = HintAssigner.generateLabels(count: 3, alphabet: alphabet, minLength: 2)
    XCTAssertTrue(labels.allSatisfy { $0.count == 2 })
  }

  func testSinglesFirstWhenItFits() {
    let eight = HintAssigner.generateLabels(count: 8, alphabet: alphabet)
    XCTAssertTrue(
      eight.allSatisfy { $0.count == 1 }, "8 items in 8-char alphabet → all 1-char labels")
  }

  func testSinglesPackedFirstWhenCountExceedsAlphabet() {
    let nine = HintAssigner.generateLabels(count: 9, alphabet: alphabet)
    XCTAssertEqual(nine.count, 9)
    assertPrefixFree(nine)
    let singles = nine.filter { $0.count == 1 }
    let doubles = nine.filter { $0.count == 2 }
    XCTAssertGreaterThan(singles.count, 0, "should use at least one single-char label")
    XCTAssertEqual(singles.count + doubles.count, 9, "every label is 1- or 2-char")
    let firstDouble = nine.firstIndex { $0.count == 2 } ?? nine.count
    let lastSingle = nine.lastIndex { $0.count == 1 } ?? -1
    XCTAssertLessThan(lastSingle, firstDouble, "singles come before doubles in output")
  }

  func testPrefixFreeOnMixedLengths() {
    let labels = HintAssigner.generateLabels(count: 200, alphabet: alphabet)
    XCTAssertEqual(labels.count, 200)
    assertPrefixFree(labels)
  }

  func testMinLengthForcesUniform() {
    let labels = HintAssigner.generateLabels(count: 9, alphabet: alphabet, minLength: 2)
    XCTAssertTrue(labels.allSatisfy { $0.count == 2 })
  }

  func testExceedingKSquaredProducesSmoothTwoAndThreeCharMix() {
    // 65 items in an 8-char alphabet (8² + 1): expands only 1 two-char leaf
    // into 3-char leaves instead of jumping to 65 uniform 3-char labels.
    let labels = HintAssigner.generateLabels(count: 65, alphabet: alphabet)
    XCTAssertEqual(labels.count, 65)
    assertPrefixFree(labels)
    let doubles = labels.filter { $0.count == 2 }
    let triples = labels.filter { $0.count == 3 }
    XCTAssertEqual(doubles.count, 63)
    XCTAssertEqual(triples.count, 2)
    XCTAssertLessThan(labels.lastIndex { $0.count == 2 }!, labels.firstIndex { $0.count == 3 }!)
  }

  func testHandAlternationPrefersAlternatingPairs() {
    let alpha = Array("asdfjkl;")
    let leftHand: Set<Character> = ["a", "s", "d", "f"]
    let labels = HintAssigner.generateLabels(
      count: 16, alphabet: alpha, leftHand: leftHand, minLength: 2)
    XCTAssertEqual(labels.count, 16)
    for label in labels {
      let chars = Array(label)
      XCTAssertEqual(chars.count, 2)
      XCTAssertNotEqual(
        leftHand.contains(chars[0]), leftHand.contains(chars[1]),
        "expected alternating-hand label, got \(label)")
    }
  }

  func testHandAlternationDominatesSyntheticScoresForPairs() {
    let alpha = Array("asjk")
    let leftHand: Set<Character> = ["a", "s"]
    let keyScores: [Character: Int] = ["a": 100, "s": 99, "j": 20, "k": 10]
    let hintAlpha = HintAlphabet(chars: alpha, leftHand: leftHand, keyScores: keyScores)

    XCTAssertLessThan(
      HintAssigner.labelCost("aj", alphabet: hintAlpha),
      HintAssigner.labelCost("as", alphabet: hintAlpha),
      "an alternating pair should cost less than a same-hand pair")

    let labels = HintAssigner.generateLabels(count: 4, alphabet: hintAlpha, minLength: 2)
    XCTAssertTrue(
      labels.allSatisfy {
        let chars = Array($0)
        return leftHand.contains(chars[0]) != leftHand.contains(chars[1])
      },
      "expected alternating pairs first, got \(labels)")
  }

  func testSingleLabelsUsePreparedAlphabetOrder() {
    let labels = HintAssigner.generateLabels(
      count: 4,
      alphabet: Array("qasz"),
      keyScores: ["s": 100, "a": 90, "q": 50, "z": 10])
    XCTAssertEqual(
      labels, ["q", "a", "s", "z"],
      "single-label assignment should consume the config-prepared alphabet without re-sorting")
  }

  func testPairsPreferHighScoredHomeRowKeys() {
    let resolved = Alphabet.resolve("<qwerty_homerow+qwerty_toprow>")
    let labels = HintAssigner.generateLabels(
      count: 6, alphabet: HintAlphabet(resolved), minLength: 2)
    let homeRow: Set<Character> = Set("asdfghjkl")
    XCTAssertTrue(
      labels.allSatisfy { Set($0).isSubset(of: homeRow) },
      "expected early pairs to stay on the home row, got \(labels)")
    XCTAssertEqual(labels.first, "fj")
  }

  func testPairsUseInferredLayoutGeometryForLayoutTokens() {
    let qwerty = Alphabet.resolve("<qwerty_homerow>")
    let colemak = Alphabet.resolve("<colemak_homerow>")
    let qwertyLabels = HintAssigner.generateLabels(
      count: 4, alphabet: HintAlphabet(qwerty), minLength: 2)
    let colemakLabels = HintAssigner.generateLabels(
      count: 4, alphabet: HintAlphabet(colemak), minLength: 2)
    XCTAssertNotEqual(qwertyLabels, colemakLabels)
    XCTAssertEqual(qwertyLabels[0], "fj")
    XCTAssertEqual(colemakLabels[0], "tn")
  }

  func testCrossHandZeroRowPenaltyAndHomeInwardRollsBeatWeakPairsAndSfbScissors() {
    let colemak = Alphabet.resolve("<colemak>")
    let qwerty = Alphabet.resolve("<qwerty>")

    // Cross-hand strong keys crush weak same-row pinkies (no cross-hand row penalty).
    XCTAssertLessThan(
      HintAssigner.labelCost("tl", resolved: colemak),
      HintAssigner.labelCost("qp", resolved: colemak))
    XCTAssertLessThan(
      HintAssigner.labelCost("fu", resolved: colemak),
      HintAssigner.labelCost("zk", resolved: colemak))
    XCTAssertLessThan(
      HintAssigner.labelCost("fu", resolved: qwerty),
      HintAssigner.labelCost("qp", resolved: qwerty))

    // Home-row inward rolls beat top pinkies, same-key double taps, SFBs and full scissors.
    for roll in ["st", "en", "rs", "ie"] {
      XCTAssertLessThan(
        HintAssigner.labelCost(roll, resolved: colemak),
        HintAssigner.labelCost("qp", resolved: colemak), "\(roll) should beat qp")
      XCTAssertLessThan(
        HintAssigner.labelCost(roll, resolved: colemak),
        HintAssigner.labelCost("tt", resolved: colemak), "\(roll) should beat same-key tt")
      XCTAssertLessThan(
        HintAssigner.labelCost(roll, resolved: colemak),
        HintAssigner.labelCost("td", resolved: colemak), "\(roll) should beat SFB td")
      XCTAssertLessThan(
        HintAssigner.labelCost(roll, resolved: colemak),
        HintAssigner.labelCost("tp", resolved: colemak), "\(roll) should beat vertical SFB tp")
      XCTAssertLessThan(
        HintAssigner.labelCost(roll, resolved: colemak),
        HintAssigner.labelCost("pc", resolved: colemak), "\(roll) should beat full scissor pc")
    }

    for roll in ["df", "kj", "sd", "lk"] {
      XCTAssertLessThan(
        HintAssigner.labelCost(roll, resolved: qwerty),
        HintAssigner.labelCost("qp", resolved: qwerty), "\(roll) should beat qp")
      XCTAssertLessThan(
        HintAssigner.labelCost(roll, resolved: qwerty),
        HintAssigner.labelCost("fg", resolved: qwerty), "\(roll) should beat SFB fg")
      XCTAssertLessThan(
        HintAssigner.labelCost(roll, resolved: qwerty),
        HintAssigner.labelCost("fr", resolved: qwerty), "\(roll) should beat vertical SFB fr")
      XCTAssertLessThan(
        HintAssigner.labelCost(roll, resolved: qwerty),
        HintAssigner.labelCost("cr", resolved: qwerty), "\(roll) should beat full scissor cr")
    }

    // Same-key double taps are cheaper than vertical SFBs and full scissors.
    XCTAssertLessThan(
      HintAssigner.labelCost("tt", resolved: colemak),
      HintAssigner.labelCost("tp", resolved: colemak))
    XCTAssertLessThan(
      HintAssigner.labelCost("tt", resolved: colemak),
      HintAssigner.labelCost("pc", resolved: colemak))
    XCTAssertLessThan(
      HintAssigner.labelCost("ff", resolved: qwerty),
      HintAssigner.labelCost("fr", resolved: qwerty))
    XCTAssertLessThan(
      HintAssigner.labelCost("ff", resolved: qwerty),
      HintAssigner.labelCost("cr", resolved: qwerty))

    // Trigrams: clean alternation beats skip-SFB and same-hand redirect.
    XCTAssertLessThan(
      HintAssigner.labelCost("tns", resolved: colemak),
      HintAssigner.labelCost("tnt", resolved: colemak), "tns avoids skip-SFB")
    XCTAssertLessThan(
      HintAssigner.labelCost("tns", resolved: colemak),
      HintAssigner.labelCost("tnp", resolved: colemak), "tns avoids vertical skip-SFB")
    XCTAssertLessThan(
      HintAssigner.labelCost("rst", resolved: colemak),
      HintAssigner.labelCost("rts", resolved: colemak), "monotonic roll beats redirect")
  }

  func testColemakHundredBalancesPrefixesAcrossBothHands() {
    let colemak = Alphabet.resolve("<colemak>")
    let labels = HintAssigner.generateLabels(count: 100, alphabet: HintAlphabet(colemak))
    XCTAssertEqual(labels.count, 100)
    assertPrefixFree(labels)

    let singles = labels.filter { $0.count == 1 }
    let doubles = labels.filter { $0.count == 2 }
    XCTAssertFalse(singles.isEmpty)
    XCTAssertFalse(doubles.isEmpty)
    XCTAssertLessThan(
      labels.lastIndex { $0.count == 1 }!,
      labels.firstIndex { $0.count == 2 }!,
      "singles must precede doubles")

    let prefixChars = Set(doubles.compactMap(\.first))
    let leftPrefixes = prefixChars.filter { colemak.leftHand.contains($0) }
    let rightPrefixes = prefixChars.filter { !colemak.leftHand.contains($0) }
    XCTAssertFalse(leftPrefixes.isEmpty, "prefixes must include left-hand keys, got \(prefixChars)")
    XCTAssertFalse(
      rightPrefixes.isEmpty, "prefixes must include right-hand keys, got \(prefixChars)")

    // Top doubles lead with home-row alternations, not awkward reaches.
    let homeRow: Set<Character> = Set("arstdhneio")
    XCTAssertTrue(
      doubles.prefix(10).allSatisfy { Set($0).isSubset(of: homeRow) },
      "expected top 10 doubles on home row, got \(Array(doubles.prefix(10)))")
  }

  func testQwertyNoCliffAt173AndSmoothMixAt362() {
    let qwerty = Alphabet.resolve("<qwerty_homerow+qwerty_toprow>")  // K = 19, K² = 361
    let homeRow: Set<Character> = Set("asdfghjkl")

    // At N = 173, home-row keys must still lead the two-char labels (no top-row fallback cliff).
    let at173 = HintAssigner.generateLabels(count: 173, alphabet: HintAlphabet(qwerty))
    XCTAssertEqual(at173.count, 173)
    assertPrefixFree(at173)
    let doubles173 = at173.filter { $0.count == 2 }
    XCTAssertTrue(
      doubles173.prefix(10).allSatisfy { Set($0).isSubset(of: homeRow) },
      "expected home-row doubles at N=173, got \(Array(doubles173.prefix(10)))")
    XCTAssertEqual(doubles173.first, "fj")

    // At N = 362 (19² + 1), smoothly mix 2-char and 3-char instead of jumping to uniform 3-char.
    let at362 = HintAssigner.generateLabels(count: 362, alphabet: HintAlphabet(qwerty))
    XCTAssertEqual(at362.count, 362)
    assertPrefixFree(at362)
    let doubles362 = at362.filter { $0.count == 2 }
    let triples362 = at362.filter { $0.count == 3 }
    XCTAssertEqual(doubles362.count, 360)
    XCTAssertEqual(triples362.count, 2)
    XCTAssertEqual(at362.first, "fj")
  }

  func testLargeMinLengthUsesBestFirstSearchWithoutOOM() {
    let colemak = Alphabet.resolve("<colemak>")
    let start = DispatchTime.now().uptimeNanoseconds
    let labels = HintAssigner.generateLabels(
      count: 50, alphabet: HintAlphabet(colemak), minLength: 6)
    let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000.0
    XCTAssertEqual(labels.count, 50)
    XCTAssertEqual(Set(labels).count, 50)
    XCTAssertTrue(labels.allSatisfy { $0.count == 6 })
    let budgetMs = ProcessInfo.processInfo.environment["CI"] != nil ? 50.0 : 5.0
    XCTAssertLessThan(elapsedMs, budgetMs, "min_length=6 generation took \(elapsedMs) ms")
    // Verify top labels avoid skip-SFBs and stay on the home row.
    let homeRow: Set<Character> = Set("arstdhneio")
    XCTAssertTrue(Set(labels[0]).isSubset(of: homeRow), "got \(labels[0])")
  }

  func testZonesConditionOnPrefixKeyInsteadOfEmittingSameKeyDouble() {
    let colemak = Alphabet.resolve("<colemak>")
    let qwerty = Alphabet.resolve("<qwerty_homerow+qwerty_toprow>")

    let colemakZoneT = HintAssigner.generateLabels(
      count: 5, alphabet: HintAlphabet(colemak), minLength: 1, prefixKey: "t")
    XCTAssertNotEqual(colemakZoneT.first, "t", "zone t must not emit tt first")
    XCTAssertEqual(colemakZoneT.first, "n", "zone t should lead with opposite-hand home index n")

    let qwertyZoneF = HintAssigner.generateLabels(
      count: 5, alphabet: HintAlphabet(qwerty), minLength: 1, prefixKey: "f")
    XCTAssertNotEqual(qwertyZoneF.first, "f", "zone f must not emit ff first")
    XCTAssertEqual(qwertyZoneF.first, "j", "zone f should lead with opposite-hand home index j")

    // End-to-end through HintAssigner.assign with .zones: place targets inside zone f / t.
    let region = CGRect(x: 0, y: 0, width: 1000, height: 400)
    let fTargets = [
      JumpTarget(
        id: "f1", frame: CGRect(x: 350, y: 50, width: 20, height: 20),
        role: "AXButton", accessibilityLabel: "f1", providerID: "test"),
      JumpTarget(
        id: "f2", frame: CGRect(x: 360, y: 80, width: 20, height: 20),
        role: "AXButton", accessibilityLabel: "f2", providerID: "test"),
    ]
    let hints = HintAssigner.assign(
      targets: fTargets, alphabet: HintAlphabet(qwerty), order: .zones, region: region)
    XCTAssertTrue(hints.allSatisfy { $0.label.hasPrefix("f") }, "\(hints.map(\.label))")
    XCTAssertNotEqual(hints[0].label, "ff")
    XCTAssertEqual(hints[0].label, "fj")
  }

  func testSpatialDispersionPreventsAdjacentTranspositions() {
    let colemak = Alphabet.resolve("<colemak>")
    let qwerty = Alphabet.resolve("<qwerty_homerow+qwerty_toprow>")

    // Two adjacent controls (40 pt apart) forced into 2-char labels must not
    // receive `tn` & `nt` on Colemak or `fj` & `jf` on QWERTY.
    let adjacent = (0..<8).map { i in
      JumpTarget(
        id: "adj-\(i)",
        frame: CGRect(x: CGFloat(100 + i * 40), y: 200, width: 32, height: 24),
        role: "AXButton",
        accessibilityLabel: "btn-\(i)",
        providerID: "test")
    }

    let colemakHints = HintAssigner.assign(
      targets: adjacent, alphabet: HintAlphabet(colemak), minLength: 2, order: .reading)
    assertPrefixFree(colemakHints.map(\.label))
    for i in 1..<colemakHints.count {
      let prev = colemakHints[i - 1].label
      let cur = colemakHints[i].label
      XCTAssertNotEqual(
        String(cur.reversed()), prev,
        "adjacent Colemak hints \(prev) and \(cur) must not be transpositions")
      XCTAssertNotEqual(
        cur.first, prev.first,
        "adjacent Colemak hints \(prev) and \(cur) should not share first char")
    }

    let qwertyHints = HintAssigner.assign(
      targets: adjacent, alphabet: HintAlphabet(qwerty), minLength: 2, order: .reading)
    assertPrefixFree(qwertyHints.map(\.label))
    for i in 1..<qwertyHints.count {
      let prev = qwertyHints[i - 1].label
      let cur = qwertyHints[i].label
      XCTAssertNotEqual(
        String(cur.reversed()), prev,
        "adjacent QWERTY hints \(prev) and \(cur) must not be transpositions")
    }
  }

  func testFiveHundredHintsUncachedAssignmentStaysFast() {
    // Perturb keyGeometry slightly to guarantee a cold cache miss on both
    // TransitionTable and labelsCache.
    let base = Alphabet.resolve("<colemak>")
    var customGeometry = base.keyGeometry
    if let z = customGeometry["z"] {
      customGeometry["z"] = Alphabet.KeyGeometry(
        row: z.row, column: z.column, hand: z.hand, finger: z.finger,
        isInnerColumn: z.isInnerColumn, effort: z.effort + 1)
    }
    let coldAlphabet = HintAlphabet(
      chars: base.chars, keyGeometry: customGeometry, leftHand: base.leftHand,
      keyScores: base.keyScores, keyRows: base.keyRows, keyColumns: base.keyColumns)

    let targets: [JumpTarget] = (0..<500).map { i -> JumpTarget in
      let x = CGFloat((i % 25) * 50)
      let y = CGFloat((i / 25) * 40)
      return JumpTarget(
        id: "t\(i)",
        frame: CGRect(x: x, y: y, width: 40, height: 24),
        role: "AXButton",
        accessibilityLabel: "item \(i)",
        providerID: "test")
    }

    let start = DispatchTime.now().uptimeNanoseconds
    let hints = HintAssigner.assign(
      targets: targets, alphabet: coldAlphabet, order: .center,
      region: CGRect(x: 0, y: 0, width: 1280, height: 800))
    let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000.0

    XCTAssertEqual(hints.count, 500)
    assertPrefixFree(hints.map(\.label))
    let budgetMs = ProcessInfo.processInfo.environment["CI"] != nil ? 25.0 : 2.0
    XCTAssertLessThan(elapsedMs, budgetMs, "cold 500-hint assignment took \(elapsedMs) ms")
  }

  func testLiteralPairsUseLiteralOrderScores() {
    let resolved = Alphabet.resolve("zsaq")
    let labels = HintAssigner.generateLabels(
      count: 3, alphabet: HintAlphabet(resolved), minLength: 2)
    XCTAssertTrue(labels[0].contains("z"))
    XCTAssertFalse(labels[0].contains("q"))
  }

  func testEmpty() {
    XCTAssertTrue(HintAssigner.generateLabels(count: 0, alphabet: alphabet).isEmpty)
  }

  /// `--multi` discovers again after every click: a target that is still
  /// there keeps its label, so the next one the user reads stays valid.
  func testReassignmentKeepsLabelsOfTargetsThatPersist() {
    let before = HintAssigner.assign(
      targets: ["Save", "Open", "Close", "Help"].map(button), alphabet: alphabet)
    XCTAssertEqual(before.map(\.label), ["a", "r", "s", "t"])

    // The click closed "Open" and revealed "Undo" ahead of the others.
    let after = HintAssigner.assign(
      targets: ["Undo", "Save", "Close", "Help"].map(button), alphabet: alphabet,
      preserving: before)
    XCTAssertEqual(
      Dictionary(uniqueKeysWithValues: after.map { ($0.target.accessibilityLabel!, $0.label) }),
      ["Save": "a", "Close": "s", "Help": "t", "Undo": "r"])
  }

  func testReassignmentStaysPrefixFreeWhenTheLabelSetChanges() {
    let before = HintAssigner.assign(targets: (0..<9).map { button("b\($0)") }, alphabet: alphabet)
    let beforeSingles = before.filter { $0.label.count == 1 }
    XCTAssertEqual(beforeSingles.count, 7)

    // Thirty targets leave room for four single letters only: targets whose
    // single survived keep it; targets whose single became a prefix get fresh
    // two-letter labels, and the whole set remains prefix-free.
    let after = HintAssigner.assign(
      targets: (0..<30).map { button("b\($0)") }, alphabet: alphabet, preserving: before)
    let labels = after.map(\.label)
    let freshSet = Set(HintAssigner.generateLabels(count: 30, alphabet: alphabet))
    XCTAssertEqual(Set(labels), freshSet)
    assertPrefixFree(labels)

    let survivingSingles = Set(freshSet.filter { $0.count == 1 })
    XCTAssertEqual(survivingSingles.count, 4)
    let afterByID = Dictionary(uniqueKeysWithValues: after.map { ($0.target.id, $0.label) })
    for hint in beforeSingles {
      if survivingSingles.contains(hint.label) {
        XCTAssertEqual(afterByID[hint.target.id], hint.label)
      } else {
        XCTAssertEqual(afterByID[hint.target.id]?.count, 2)
      }
    }
  }

  func testReassignmentMatchesTargetsByWhatTheyAreNotTheirWalkID() {
    let before = HintAssigner.assign(
      targets: [button("Save", id: "ax-1-r-1"), button("Save", x: 200, id: "ax-1-r-2")],
      alphabet: alphabet)
    // New walk ids, same controls; the second button moved.
    let after = HintAssigner.assign(
      targets: [button("Save", x: 300, id: "ax-1-r-9"), button("Save", id: "ax-1-r-7")],
      alphabet: alphabet, preserving: before)
    XCTAssertEqual(after.map(\.label), ["r", "a"])
  }

  /// Appending status-bar hints to a prepared model keeps the prepared app
  /// labels untouched whenever disjoint prefix-free labels fit, and falls back
  /// to a full prefix-free re-assign when the alphabet is exhausted.
  func testAssignAppendingKeepsPreparedLabelsAndStaysPrefixFree() {
    let extras = ["bar-1", "bar-2", "bar-3"].map { button($0) }

    // 1-char case: 4 app targets + 3 bar targets fit in 8 single-char labels.
    let small = HintAssigner.assign(
      targets: (0..<4).map { button("a\($0)") }, alphabet: alphabet)
    let smallMerged = HintAssigner.assignAppending(
      existing: small, additional: extras, alphabet: alphabet)
    XCTAssertEqual(Array(smallMerged.prefix(small.count)).map(\.label), small.map(\.label))
    assertPrefixFree(smallMerged.map(\.label))

    // Mixed 1+2-char case: 12 app targets + 3 bar targets fit without touching
    // any prepared app label.
    let medium = HintAssigner.assign(
      targets: (0..<12).map { button("m\($0)") }, alphabet: alphabet)
    let mediumMerged = HintAssigner.assignAppending(
      existing: medium, additional: extras, alphabet: alphabet)
    XCTAssertEqual(Array(mediumMerged.prefix(medium.count)).map(\.label), medium.map(\.label))
    XCTAssertEqual(mediumMerged.count, medium.count + extras.count)
    assertPrefixFree(mediumMerged.map(\.label))

    // Tight alphabet: all 8 single-char labels used -> must fall back cleanly
    // and still produce a valid prefix-free assignment for all 11 targets.
    let fullSingles = HintAssigner.assign(
      targets: (0..<8).map { button("f\($0)") }, alphabet: alphabet)
    let fallbackMerged = HintAssigner.assignAppending(
      existing: fullSingles, additional: extras, alphabet: alphabet)
    XCTAssertEqual(fallbackMerged.count, 11)
    assertPrefixFree(fallbackMerged.map(\.label))
  }

  /// Zero-alloc cache fingerprints must distinguish scoring tables, hand
  /// splits, and full physical geometry for identical alphabets.
  func testCacheDistinguishesHandSplitsKeyScoresAndGeometryForSameAlphabet() {
    let alpha = Array("asjk")
    let splitA = HintAssigner.generateLabels(
      count: 4, alphabet: alpha, leftHand: Set("as"),
      keyScores: ["a": 100, "s": 90, "j": 80, "k": 70], minLength: 2)
    let splitB = HintAssigner.generateLabels(
      count: 4, alphabet: alpha, leftHand: Set("aj"),
      keyScores: ["a": 100, "s": 90, "j": 80, "k": 70], minLength: 2)
    XCTAssertNotEqual(splitA, splitB)

    let scoreA = HintAssigner.generateLabels(
      count: 4, alphabet: alpha, leftHand: Set("as"),
      keyScores: ["a": 100, "s": 10, "j": 100, "k": 10], minLength: 2)
    let scoreB = HintAssigner.generateLabels(
      count: 4, alphabet: alpha, leftHand: Set("as"),
      keyScores: ["a": 10, "s": 100, "j": 10, "k": 100], minLength: 2)
    XCTAssertEqual(scoreA.first, "aj")
    XCTAssertEqual(scoreB.first, "sk")

    // Changing only physical finger/effort in KeyGeometry invalidates the cache.
    let geomA: [Character: Alphabet.KeyGeometry] = [
      "a": .init(row: 2, column: 3, hand: .left, finger: 3, isInnerColumn: false, effort: 100),
      "s": .init(row: 2, column: 2, hand: .left, finger: 2, isInnerColumn: false, effort: 150),
      "j": .init(row: 2, column: 6, hand: .right, finger: 4, isInnerColumn: false, effort: 100),
      "k": .init(row: 2, column: 7, hand: .right, finger: 5, isInnerColumn: false, effort: 150),
    ]
    let geomB: [Character: Alphabet.KeyGeometry] = [
      "a": .init(row: 2, column: 3, hand: .left, finger: 3, isInnerColumn: false, effort: 150),
      "s": .init(row: 2, column: 2, hand: .left, finger: 2, isInnerColumn: false, effort: 100),
      "j": .init(row: 2, column: 6, hand: .right, finger: 4, isInnerColumn: false, effort: 150),
      "k": .init(row: 2, column: 7, hand: .right, finger: 5, isInnerColumn: false, effort: 100),
    ]
    let labelsA = HintAssigner.generateLabels(
      count: 2, alphabet: HintAlphabet(chars: alpha, keyGeometry: geomA), minLength: 2)
    let labelsB = HintAssigner.generateLabels(
      count: 2, alphabet: HintAlphabet(chars: alpha, keyGeometry: geomB), minLength: 2)
    XCTAssertEqual(labelsA.first, "aj")
    XCTAssertEqual(labelsB.first, "sk")
  }

  private func assertPrefixFree(
    _ labels: [String], file: StaticString = #filePath, line: UInt = #line
  ) {
    XCTAssertEqual(Set(labels).count, labels.count, "labels must be unique", file: file, line: line)
    let sorted = labels.sorted()
    for i in 1..<sorted.count {
      XCTAssertFalse(
        sorted[i].hasPrefix(sorted[i - 1]),
        "label \(sorted[i]) starts with label \(sorted[i - 1])",
        file: file, line: line)
    }
  }

  private func button(_ label: String) -> JumpTarget {
    button(label, x: 0, id: label)
  }

  private func button(_ label: String, x: CGFloat = 0, id: String) -> JumpTarget {
    JumpTarget(
      id: id, frame: CGRect(x: x, y: 10, width: 80, height: 24), role: "AXButton",
      accessibilityLabel: label, providerID: "accessibility")
  }

  private func check(count: Int) {
    let labels = HintAssigner.generateLabels(count: count, alphabet: alphabet)
    XCTAssertEqual(labels.count, count, "expected \(count) labels")
    assertPrefixFree(labels)
  }
}
