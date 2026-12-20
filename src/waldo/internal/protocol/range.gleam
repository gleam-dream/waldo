//// Ascending integer folds that do nothing when the range is empty.

/// Folds `run` over `from`, `from + 1`, …, `to - 1`.
pub fn fold(from: Int, to: Int, acc: acc, run: fn(acc, Int) -> acc) -> acc {
  case from >= to {
    True -> acc
    False -> fold(from + 1, to, run(acc, from), run)
  }
}
