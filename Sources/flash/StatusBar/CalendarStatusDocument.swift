import Foundation
import os

/// The core `#{flash.calendar}` value: local time, today's date, the previous, current and
/// next months side by side, the day's progress through its week, month,
/// quarter and year, and the time zone, daylight-saving and moon facts of the
/// day. Everything derives from the date and timezone alone.
///
/// Three rounded frames structure it: the clock under a heading of the date,
/// the time and the zone, the three months, and the day's progress beside its
/// facts, split by the frame's own divider.
enum CalendarStatusDocument {
  /// Columns of every calendar: the content, and a frame and a space on each
  /// side of it.
  static let columns = contentColumns + 4
  /// Content columns inside the frames: three months and the gaps between them.
  private static let contentColumns = 3 * monthWidth + 2 * monthGap
  private static let monthWidth = 23
  private static let monthGap = 3
  private static let footerWidth = 36
  private static let footerGap = 3
  private static let clockWidth = 33
  private static let barWidth = 20
  private static let frameStyle = "dim"
  private static let months = [
    "January", "February", "March", "April", "May", "June",
    "July", "August", "September", "October", "November", "December",
  ]
  private static let weekdays = [
    "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday",
  ]
  private static let weekdayHeader = "Mo Tu We Th Fr Sa Su"
  private static let moonPhases = [
    "New moon", "Waxing crescent", "First quarter", "Waxing gibbous",
    "Full moon", "Waning gibbous", "Last quarter", "Waning crescent",
  ]

  /// One line of status-format markup and its width in terminal cells.
  private struct Line {
    var markup = ""
    var width = 0

    mutating func append(_ text: String, _ style: String = "") {
      append(markup: style.isEmpty ? text : "#[\(style)]\(text)#[default]", width: text.count)
    }

    mutating func append(markup: String, width: Int) {
      self.markup += markup
      self.width += width
    }

    mutating func append(_ line: Line) {
      append(markup: line.markup, width: line.width)
    }

    mutating func pad(to column: Int) {
      append(String(repeating: " ", count: max(0, column - width)))
    }
  }

  /// Cached calendar body for one local calendar day and DST interval: the
  /// three-month grid, progress bars, timezone/DST facts and 31-day Meeus moon
  /// ephemeris depend only on the local date and offset period.
  private struct DayCacheEntry {
    var timeZoneID: String
    var gmtOffset: Int
    var isDST: Bool
    var validFrom: Date
    var validUntil: Date
    var titleMarkup: String
    var titleWidth: Int
    var body: String
  }

  private struct MinuteHeaderCacheEntry {
    var timeZoneID: String
    var gmtOffset: Int
    var minuteBucket: Int64
    var titleMarkup: String
    var header: String
  }

  private struct CacheState: Sendable {
    var dayCache: DayCacheEntry?
    var minuteHeaderCache: MinuteHeaderCacheEntry?
    var dayBodyComputations = 0
  }

  private static let cache = OSAllocatedUnfairLock(initialState: CacheState())
  /// Counts day-body computations (months + progress + moon ephemeris) so
  /// tests can assert day-level caching deterministically.
  static var dayBodyComputationsForTesting: Int {
    cache.withLock { $0.dayBodyComputations }
  }

  static func resetCacheForTesting() {
    cache.withLock { state in
      state.dayCache = nil
      state.minuteHeaderCache = nil
      state.dayBodyComputations = 0
    }
  }

  private static let plainBottomLine: String = bottom().markup
  private static let clockLeftPad = (contentColumns - clockWidth) / 2
  private static let clockRowPrefix =
    "#[\(frameStyle)]│#[default] " + String(repeating: " ", count: clockLeftPad)
  private static let clockRowSuffix = " #[\(frameStyle)]│#[default]"

  /// Static clock dial (120 border dots + 12 hour numerals), computed once.
  private static let emptyDial: [[Character]] = {
    var face = Array(repeating: Array(repeating: Character(" "), count: clockWidth), count: 17)
    for degree in stride(from: 0, to: 360, by: 3) {
      let angle = Double(degree) * Double.pi / 180
      let x = 16 + Int((sin(angle) * 16).rounded())
      let y = 8 - Int((cos(angle) * 8).rounded())
      face[y][x] = "."
    }
    for (label, x, y) in [
      ("12", 15, 0), ("1", 24, 1), ("2", 30, 4), ("3", 32, 8),
      ("4", 30, 12), ("5", 24, 15), ("6", 16, 16), ("7", 8, 15),
      ("8", 2, 12), ("9", 0, 8), ("10", 1, 4), ("11", 7, 1),
    ] {
      for (offset, character) in label.enumerated() { face[y][x + offset] = character }
    }
    return face
  }()

  static func render(now: Date, timeZone: TimeZone) -> String {
    let gmtOffset = timeZone.secondsFromGMT(for: now)
    let isDST = timeZone.isDaylightSavingTime(for: now)
    let timeZoneID = timeZone.identifier

    let dayEntry: DayCacheEntry
    let cachedDay = cache.withLock { $0.dayCache }

    if let cachedDay,
      cachedDay.timeZoneID == timeZoneID,
      cachedDay.gmtOffset == gmtOffset,
      cachedDay.isDST == isDST,
      now >= cachedDay.validFrom,
      now < cachedDay.validUntil
    {
      dayEntry = cachedDay
    } else {
      guard
        let computed = computeDayEntry(
          now: now, timeZone: timeZone, gmtOffset: gmtOffset, isDST: isDST)
      else { return "" }
      cache.withLock { state in
        state.dayCache = computed
        state.dayBodyComputations += 1
      }
      dayEntry = computed
    }

    let unixSeconds = Int64(floor(now.timeIntervalSince1970))
    let localSeconds = unixSeconds + Int64(gmtOffset)
    let secondsInDay = Int(((localSeconds % 86_400) + 86_400) % 86_400)
    let hour = secondsInDay / 3_600
    let minute = (secondsInDay % 3_600) / 60
    let second = secondsInDay % 60
    let minuteBucket = localSeconds >= 0 ? localSeconds / 60 : (localSeconds - 59) / 60

    let header: String
    let cachedHeader = cache.withLock { $0.minuteHeaderCache }

    if let cachedHeader,
      cachedHeader.timeZoneID == timeZoneID,
      cachedHeader.gmtOffset == gmtOffset,
      cachedHeader.minuteBucket == minuteBucket,
      cachedHeader.titleMarkup == dayEntry.titleMarkup
    {
      header = cachedHeader.header
    } else {
      let title = Line(markup: dayEntry.titleMarkup, width: dayEntry.titleWidth)
      var time = Line()
      time.append(twoDigits(hour) + ":" + twoDigits(minute), "bold")
      time.append(" · " + timeZoneID, "dim")
      let computedHeader = top(title, trailing: time).markup
      cache.withLock { state in
        state.minuteHeaderCache = MinuteHeaderCacheEntry(
          timeZoneID: timeZoneID, gmtOffset: gmtOffset, minuteBucket: minuteBucket,
          titleMarkup: dayEntry.titleMarkup, header: computedHeader)
      }
      header = computedHeader
    }

    var result = header
    result.reserveCapacity(header.utf8.count + dayEntry.body.utf8.count + 2_048)
    for face in clockLines(hour: hour, minute: minute, second: second) {
      result += "\n"
      result += clockRowPrefix
      if face.contains("#") {
        result += face.replacingOccurrences(of: "#", with: "##")
      } else {
        result += face
      }
      let trailingSpaces = max(0, contentColumns - clockLeftPad - face.count)
      if trailingSpaces > 0 {
        result += String(repeating: " ", count: trailingSpaces)
      }
      result += clockRowSuffix
    }
    result += "\n"
    result += plainBottomLine
    result += "\n"
    result += dayEntry.body
    return result
  }

  /// Computes the day-stable header title and full body (three-month calendar,
  /// progress bars, timezone, DST and Moon facts) for the local day and DST
  /// interval containing `now`.
  private static func computeDayEntry(
    now: Date, timeZone: TimeZone, gmtOffset: Int, isDST: Bool
  ) -> DayCacheEntry? {
    var calendar = Calendar(identifier: .iso8601)
    calendar.timeZone = timeZone
    let date = calendar.dateComponents([.year, .month, .day, .weekday, .weekOfYear], from: now)
    guard let year = date.year, let month = date.month, let day = date.day,
      let weekday = date.weekday, let week = date.weekOfYear,
      let today = calendar.dateInterval(of: .day, for: now),
      let monthStart = calendar.dateInterval(of: .month, for: now)?.start,
      let previous = calendar.date(byAdding: .month, value: -1, to: monthStart),
      let next = calendar.date(byAdding: .month, value: 1, to: monthStart),
      let monthDays = calendar.range(of: .day, in: .month, for: now)?.count,
      let quarterStart = calendar.date(
        from: DateComponents(year: year, month: month - (month - 1) % 3)),
      let quarterEnd = calendar.date(byAdding: .month, value: 3, to: quarterStart),
      let yearDay = calendar.ordinality(of: .day, in: .year, for: now),
      let yearDays = calendar.range(of: .day, in: .year, for: now)?.count
    else { return nil }

    var validFrom = today.start
    var validUntil = today.end
    if let nextTransition = timeZone.nextDaylightSavingTimeTransition(after: now),
      nextTransition < validUntil
    {
      validUntil = nextTransition
    }
    if let earlier = timeZone.nextDaylightSavingTimeTransition(
      after: today.start.addingTimeInterval(-1)),
      earlier <= now
    {
      validFrom = max(validFrom, earlier)
    }

    var title = Line()
    title.append("\(weekdays[weekday - 1]), \(months[month - 1]) \(day), \(year)", "bold")

    var lines: [Line] = []
    var calendarTitle = Line()
    calendarTitle.append("Calendar", "bold")
    lines.append(top(calendarTitle))
    let blocks = [
      monthLines(previous, calendar: calendar),
      monthLines(monthStart, calendar: calendar, today: day, week: week),
      monthLines(next, calendar: calendar),
    ]
    for row in 0..<(blocks.map(\.count).max() ?? 0) {
      var line = Line()
      for (index, block) in blocks.enumerated() where row < block.count {
        line.pad(to: index * (monthWidth + monthGap))
        line.append(block[row])
      }
      lines.append(framed(line))
    }
    lines.append(bottom())

    var progress: [Line] = []
    for (label, elapsed, total) in [
      ("Week \(twoDigits(week))", (weekday + 5) % 7 + 1, 7),
      (months[month - 1], day, monthDays),
      (
        "Q\((month + 2) / 3)", daysBetween(quarterStart, today.start, calendar: calendar) + 1,
        daysBetween(quarterStart, quarterEnd, calendar: calendar)
      ),
      (String(year), yearDay, yearDays),
    ] {
      if !progress.isEmpty { progress.append(Line()) }
      progress.append(contentsOf: progressLines(label, elapsed: elapsed, total: total))
    }

    var facts: [Line] = []
    for (label, value) in [
      ("Time zone", timeZoneFact(now: now, timeZone: timeZone)),
      ("DST", daylightSavingFact(now: now, today: today.start, calendar: calendar)),
      ("Moon", moonFact(today: today, calendar: calendar)),
    ] {
      if !facts.isEmpty { facts.append(Line()) }
      facts.append(contentsOf: factLines(label, value))
    }
    var progressTitle = Line()
    progressTitle.append("Progress", "bold")
    var factsTitle = Line()
    factsTitle.append("Today", "bold")
    lines.append(top(progressTitle, pane: (factsTitle, divider: footerWidth + 1)))
    for row in 0..<max(progress.count, facts.count) {
      var line = row < progress.count ? progress[row] : Line()
      line.pad(to: footerWidth + 1)
      line.append("│", frameStyle)
      if row < facts.count, !facts[row].markup.isEmpty {
        line.pad(to: footerWidth + footerGap)
        line.append(facts[row])
      }
      lines.append(framed(line))
    }
    lines.append(bottom(divider: footerWidth + 1))

    return DayCacheEntry(
      timeZoneID: timeZone.identifier, gmtOffset: gmtOffset, isDST: isDST,
      validFrom: validFrom, validUntil: validUntil,
      titleMarkup: title.markup, titleWidth: title.width,
      body: lines.map(\.markup).joined(separator: "\n"))
  }

  /// A frame's top edge, its title set into it: `╭─ title ───── trailing ─╮`.
  /// A pane, the bottom frame's second, raises a `┬` over the divider at
  /// that content column and takes its own title after it.
  private static func top(
    _ title: Line, trailing: Line? = nil, pane: (title: Line, divider: Int)? = nil
  ) -> Line {
    var line = Line()
    line.append("╭─", frameStyle)
    line.append(" ")
    line.append(title)
    line.append(" ")
    if let pane {
      line.append(String(repeating: "─", count: max(1, 2 + pane.divider - line.width)), frameStyle)
      line.append("┬─", frameStyle)
      line.append(" ")
      line.append(pane.title)
      line.append(" ")
    }
    let tail = trailing.map { $0.width + 3 } ?? 0
    line.append(String(repeating: "─", count: max(1, columns - 1 - tail - line.width)), frameStyle)
    if let trailing {
      line.append(" ")
      line.append(trailing)
      line.append(" ─", frameStyle)
    }
    line.append("╮", frameStyle)
    return line
  }

  /// A frame's bottom edge, with a `┴` under a pane divider.
  private static func bottom(divider: Int? = nil) -> Line {
    var line = Line()
    line.append("╰", frameStyle)
    if let divider {
      line.append(String(repeating: "─", count: 1 + divider), frameStyle)
      line.append("┴", frameStyle)
    }
    line.append(String(repeating: "─", count: columns - 1 - line.width), frameStyle)
    line.append("╯", frameStyle)
    return line
  }

  /// One content line between a frame's sides.
  private static func framed(_ content: Line) -> Line {
    var line = Line()
    line.append("│", frameStyle)
    line.append(" ")
    line.append(content)
    line.pad(to: 2 + contentColumns)
    line.append(" ")
    line.append("│", frameStyle)
    return line
  }

  private static func clockLines(hour: Int, minute: Int, second: Int) -> [String] {
    var face = emptyDial

    func hand(turn: Double, radius: Double, stroke: Character) {
      let angle = turn * 2 * Double.pi
      // Terminal cells are about twice as tall as they are wide.
      let dx = sin(angle) * radius
      let dy = -cos(angle) * radius / 2
      let steps = Int(ceil(max(abs(dx), abs(dy))))
      for step in 1...steps {
        let x = 16 + Int((dx * Double(step) / Double(steps)).rounded())
        let y = 8 + Int((dy * Double(step) / Double(steps)).rounded())
        face[y][x] = stroke
      }
    }

    let minutes = Double(minute) + Double(second) / 60
    hand(turn: Double(second) / 60, radius: 14, stroke: ".")
    hand(turn: minutes / 60, radius: 12, stroke: "+")
    hand(turn: (Double(hour % 12) + minutes / 60) / 12, radius: 8, stroke: "#")
    face[8][16] = "o"
    return face.map { row in
      var end = row.count
      while end > 0 && row[end - 1] == " " { end -= 1 }
      return String(row[..<end])
    }
  }

  private static func monthLines(
    _ start: Date, calendar: Calendar, today: Int? = nil, week currentWeek: Int? = nil
  ) -> [Line] {
    guard let days = calendar.range(of: .day, in: .month, for: start) else { return [] }
    let month = calendar.component(.month, from: start)
    let year = calendar.component(.year, from: start)
    let leading = (calendar.component(.weekday, from: start) + 5) % 7
    let title = "\(months[month - 1]) \(year)"
    var titleLine = Line()
    titleLine.pad(to: 3 + (weekdayHeader.count - title.count) / 2)
    titleLine.append(title, today == nil ? "" : "bold")
    var header = Line()
    header.append("Wk " + weekdayHeader, "dim")
    var lines = [titleLine, header]
    for row in 0..<((leading + days.count + 6) / 7) {
      var line = Line()
      let monday = calendar.date(byAdding: .day, value: row * 7 - leading, to: start) ?? start
      let week = calendar.component(.weekOfYear, from: monday)
      line.append(twoDigits(week), week == currentWeek ? "bold" : "dim")
      for column in 0..<7 {
        let day = row * 7 + column - leading + 1
        guard day <= days.count else { break }
        line.append(" ")
        guard days.contains(day) else {
          line.append("  ")
          continue
        }
        let value = String(format: "%2d", day)
        line.append(value, day == today ? "bold,reverse" : column >= 5 ? "dim" : "")
      }
      lines.append(line)
    }
    return lines
  }

  /// The label with the days left at the pane's edge, over the meter and its
  /// count, the count ending at that same edge.
  private static func progressLines(_ label: String, elapsed: Int, total: Int) -> [Line] {
    let left = total - elapsed
    let remaining = left == 0 ? "last day" : left == 1 ? "1 day left" : "\(left) days left"
    var title = Line()
    title.append(label, "bold")
    title.pad(to: footerWidth - remaining.count)
    title.append(remaining, "dim")
    var meter = Line()
    meter.append(
      markup: "#[bg=colour238]#[meter=\(barWidth)/\(total)]\(elapsed)#[nometer]#[default]",
      width: barWidth)
    let count = "\(elapsed)/\(total)"
    meter.pad(to: footerWidth - count.count)
    meter.append(count)
    return [title, meter]
  }

  private static func factLines(_ label: String, _ value: String) -> [Line] {
    var title = Line()
    title.append(label, "bold")
    var lines = [title]
    var line = Line()
    for word in value.split(separator: " ") {
      if line.width > 0, line.width + 1 + word.count > footerWidth {
        lines.append(line)
        line = Line()
      }
      if line.width > 0 { line.append(" ") }
      line.append(String(word))
    }
    if line.width > 0 { lines.append(line) }
    return lines
  }

  private static func timeZoneFact(now: Date, timeZone: TimeZone) -> String {
    let offset = "UTC" + offset(timeZone.secondsFromGMT(for: now))
    guard
      let name = timeZone.localizedName(
        for: timeZone.isDaylightSavingTime(for: now) ? .daylightSaving : .standard,
        locale: Locale(identifier: "en_US_POSIX"))
    else { return offset }
    return offset + " · " + name
  }

  /// The next daylight-saving transition as the wall clock sees it.
  private static func daylightSavingFact(now: Date, today: Date, calendar: Calendar) -> String {
    let timeZone = calendar.timeZone
    guard let transition = timeZone.nextDaylightSavingTimeTransition(after: now) else {
      return "Not observed"
    }
    let before = clock(transition, offset: timeZone.secondsFromGMT(for: transition - 1))
    let after = clock(transition, offset: timeZone.secondsFromGMT(for: transition))
    let verb = timeZone.isDaylightSavingTime(for: transition) ? "Starts" : "Ends"
    let days = daysBetween(today, calendar.startOfDay(for: transition), calendar: calendar)
    guard days > 0 else { return "\(verb) today · \(before) → \(after)" }
    return "\(verb) \(shortDate(transition, calendar: calendar)) · \(before) → \(after) · "
      + (days == 1 ? "tomorrow" : "in \(days) days")
  }

  /// Today's phase, the lit fraction at local noon, and the dates of the next
  /// new and full moons. A principal phase names the local day its instant
  /// falls in; the days between take the name of their quarter.
  private static func moonFact(today: DateInterval, calendar: Calendar) -> String {
    let start = moonElongation(today.start)
    let end = start + normalized(moonElongation(today.end) - start)
    let noon = moonElongation(today.start + today.duration / 2)
    let phase =
      floor(end / 90) > floor(start / 90)
      ? moonPhases[Int(end / 90) % 4 * 2] : moonPhases[Int(noon / 90) * 2 + 1]
    let lit = Int(((1 - cos(noon * .pi / 180)) / 2 * 100).rounded())
    var facts = [phase, "\(lit)% lit"]
    var pending: [(elongation: Double, name: String)] = [(180, "full"), (360, "new")]
    var day = today.end
    var elongation = moonElongation(day)
    // A lunation is under 30 days, so each principal phase recurs within 31.
    for _ in 0..<31 where !pending.isEmpty {
      guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
      let reached = elongation + normalized(moonElongation(next) - elongation)
      if let index = pending.firstIndex(where: {
        elongation < $0.elongation && $0.elongation <= reached
      }) {
        facts.append(
          pending.remove(at: index).name + " " + shortDate(day, calendar: calendar, weekday: false))
      }
      day = next
      elongation = normalized(reached)
    }
    return facts.joined(separator: " · ")
  }

  /// The largest periodic terms of the Moon's longitude: multiples of the
  /// mean elongation, the Sun's and the Moon's mean anomalies and the Moon's
  /// argument of latitude, and the amplitude in degrees (Meeus,
  /// *Astronomical Algorithms*, table 47.A).
  private static let moonLongitudeTerms: [(Double, Double, Double, Double, Double)] = [
    (0, 0, 1, 0, 6.288_774), (2, 0, -1, 0, 1.274_027), (2, 0, 0, 0, 0.658_314),
    (0, 0, 2, 0, 0.213_618), (0, 1, 0, 0, -0.185_116), (0, 0, 0, 2, -0.114_332),
    (2, 0, -2, 0, 0.058_793), (2, -1, -1, 0, 0.057_066), (2, 0, 1, 0, 0.053_322),
    (2, -1, 0, 0, 0.045_758), (0, 1, -1, 0, -0.040_923), (1, 0, 0, 0, -0.034_720),
    (0, 1, 1, 0, -0.030_383), (2, 0, 0, -2, 0.015_327), (0, 0, 1, 2, -0.012_528),
    (0, 0, 1, -2, 0.010_980), (4, 0, -1, 0, 0.010_675), (0, 0, 3, 0, 0.010_034),
  ]

  /// The Moon's elongation from the Sun in degrees, 0 at new moon and 180 at
  /// full moon: the mean elongation, plus the Moon's periodic terms, minus
  /// the Sun's equation of the centre. Within a few hundredths of a degree,
  /// a few minutes of the Moon's motion.
  static func moonElongation(_ date: Date) -> Double {
    let t = (date.timeIntervalSince1970 / 86_400 - 10_957.5) / 36_525
    let d = 297.850_192_1 + 445_267.111_403_4 * t
    let sun = 357.529_109_2 + 35_999.050_290_9 * t
    let moon = 134.963_396_4 + 477_198.867_505_5 * t
    let latitude = 93.272_095_0 + 483_202.017_523_3 * t
    func sine(_ degrees: Double) -> Double {
      sin(degrees.truncatingRemainder(dividingBy: 360) * .pi / 180)
    }
    let periodic = moonLongitudeTerms.reduce(0) { sum, term in
      sum + term.4 * sine(term.0 * d + term.1 * sun + term.2 * moon + term.3 * latitude)
    }
    return normalized(d + periodic - 1.914_602 * sine(sun) - 0.019_993 * sine(2 * sun))
  }

  private static func normalized(_ degrees: Double) -> Double {
    let value = degrees.truncatingRemainder(dividingBy: 360)
    return value < 0 ? value + 360 : value
  }

  private static func daysBetween(_ start: Date, _ end: Date, calendar: Calendar) -> Int {
    calendar.dateComponents([.day], from: start, to: end).day ?? 0
  }

  private static func shortDate(_ date: Date, calendar: Calendar, weekday: Bool = true) -> String {
    let parts = calendar.dateComponents([.month, .day, .weekday], from: date)
    let day = "\(months[(parts.month ?? 1) - 1].prefix(3)) \(parts.day ?? 1)"
    return weekday ? "\(weekdays[(parts.weekday ?? 1) - 1].prefix(3)) \(day)" : day
  }

  private static func clock(_ date: Date, offset: Int) -> String {
    let minutes = ((Int(date.timeIntervalSince1970) + offset) / 60 % 1_440 + 1_440) % 1_440
    return twoDigits(minutes / 60) + ":" + twoDigits(minutes % 60)
  }

  private static func offset(_ seconds: Int) -> String {
    let minutes = abs(seconds) / 60
    return (seconds < 0 ? "-" : "+") + twoDigits(minutes / 60) + ":" + twoDigits(minutes % 60)
  }

  private static func twoDigits(_ value: Int) -> String { String(format: "%02d", value) }
}
