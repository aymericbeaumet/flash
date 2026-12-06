import Foundation

/// The which-key palette: after a NORMAL prefix pause, the keys that can
/// follow it and what each runs. Pure over the interpreter state and compiled mappings.
enum WhichKey {
  struct Entry: Equatable {
    /// The next key, spelled as the mappings page spells keys.
    let key: String
    /// What it runs: the command's words, or how many longer mappings
    /// continue through it.
    let title: String
  }

  /// The accepted continuations of `pending`, configured commands first,
  /// then built-in selectors, with each next key appearing once.
  /// Reads the trie's precomputed per-node entries and static built-in tables
  /// without scanning `mappings.ordered` or re-interpreting characters.
  static func entries(
    after pending: String, in mappings: CompiledMappings,
    literal: Bool = false, includeRoot: Bool = false
  ) -> [Entry] {
    let trie = mappings.trie
    if literal {
      guard includeRoot || !pending.isEmpty else { return [] }
      let nodeID = pending.isEmpty ? KeyTrie.rootID : trie.nodeID(forEncodedSequence: pending)
      guard nodeID != KeyTrie.invalidID else { return [] }
      return trie.nodes[Int(nodeID)].precomputedWhichKeyEntries
    }

    let state = PendingInput.decode(pending, in: trie)
    switch state {
    case .empty:
      guard includeRoot else { return [] }
      return trie.nodes[Int(KeyTrie.rootID)].precomputedWhichKeyEntries

    case .awaitingRegister:
      return WhichKeyStaticTables.registerEntries

    case .awaitingMark(let op):
      return op == "m" ? WhichKeyStaticTables.markSetEntries : WhichKeyStaticTables.markJumpEntries

    case .awaitingMacro(let op, _):
      return op == "q"
        ? WhichKeyStaticTables.macroRecordEntries : WhichKeyStaticTables.macroPlayEntries

    case .awaitingCharacter, .awaitingReplace:
      return []

    case .awaitingOperator(let op, _, _, _, let stage):
      return OperatorPendingInterpreter.whichKeyEntries(for: op, stage: stage)

    case .sequence(let leadingCount, let register, let count, let nodeID, let unmatchedPrefix):
      let isRoot = nodeID == KeyTrie.rootID && unmatchedPrefix == nil
      guard includeRoot || !isRoot else { return [] }

      if nodeID == KeyTrie.invalidID {
        guard mappings.readsVimKeys, let unmatchedPrefix else { return [] }
        if unmatchedPrefix == "m" { return WhichKeyStaticTables.markSetEntries }
        if unmatchedPrefix == "'" || unmatchedPrefix == "`" {
          return WhichKeyStaticTables.markJumpEntries
        }
        return []
      }

      let node = trie.nodes[Int(nodeID)]
      let hasTypedCount = leadingCount != nil || count != nil
      let hasRegister = register != nil

      if !hasTypedCount && !hasRegister {
        return node.precomputedWhichKeyEntriesWithMarkFallback ?? node.precomputedWhichKeyEntries
      }

      var configured: [Entry] = []
      configured.reserveCapacity(node.whichKeyChildren.count)
      for child in node.whichKeyChildren {
        if isRoot, child.isInterceptableAtRoot {
          if child.atomString == "0" {
            if count != nil { continue }
          } else {
            continue
          }
        }
        if let action = child.exactAction,
          (hasTypedCount && child.isCountSensitive) || (hasRegister && child.isRegisterSensitive)
        {
          let adjusted = NormalModeInterpreter.continuationAction(
            action, state: state, sequence: child.exactSequence)
          configured.append(Entry(key: child.displayKey, title: title(of: adjusted)))
        } else {
          configured.append(child.entry)
        }
      }

      if mappings.readsVimKeys, node.depth == 1,
        node.sequence == "m" || node.sequence == "'" || node.sequence == "`"
      {
        let fallbackTable =
          node.sequence == "m"
          ? WhichKeyStaticTables.markSetEntries
          : WhichKeyStaticTables.markJumpEntries
        for entry in fallbackTable {
          if let byte = entry.key.utf8.first, entry.key.utf8.count == 1,
            node.hasDirectASCIIChild(byte)
          {
            continue
          }
          configured.append(entry)
        }
      }
      return configured
    }
  }

  static func keyOrder(_ lhs: Entry, _ rhs: Entry) -> Bool {
    let left = lhs.key.lowercased()
    let right = rhs.key.lowercased()
    return left == right ? lhs.key > rhs.key : left < right
  }

  /// A row as the palette draws it: the whole sequence on the chip, with
  /// what is already typed faded as a hint chip fades its typed letters.
  struct Row: Equatable {
    let label: String
    let title: String
  }

  /// What `pending` shows as already typed: its register and count as
  /// typed, then the prefix keys spelled as the mappings page spells them.
  /// Empty when no prefix is pending, a count alone included.
  static func typed(_ pending: String) -> String {
    NormalModeInterpreter.pendingDisplay(pending)
  }

  /// The palette for `pending`: what is typed, and one row per next key
  /// whose chip starts with it, so the user sees exactly where they are.
  static func rows(
    after pending: String, in mappings: CompiledMappings,
    literal: Bool = false, includeRoot: Bool = false
  ) -> (typed: String, entries: [Row]) {
    let typed =
      literal
      ? NormalModeDispatcher.displayMappingKey(pending)
      : includeRoot && NormalModeInterpreter.pendingPrefix(pending).isEmpty
        ? NormalModeInterpreter.pendingLead(pending) : typed(pending)
    return (
      typed,
      entries(after: pending, in: mappings, literal: literal, includeRoot: includeRoot)
        .map { Row(label: typed + $0.key, title: $0.title) }
    )
  }

  /// A command as its words (`tab next`), a script as its argv, or a chained sequence.
  static func title(of action: MappingCommand) -> String {
    switch action {
    case .flashCommand: return action.argv.dropFirst().joined(separator: " ")
    case .shellCommand(let argv): return argv.joined(separator: " ")
    case .sequence(let steps): return steps.map(title(of:)).joined(separator: " → ")
    }
  }
}
