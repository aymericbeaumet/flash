//! Flashlight answer engines behind one synchronous evaluator:
//! calculator (with ECB currency rates), CSS color conversions, and world clocks
//! over an AOT timezone alias table + lazy `/usr/share/zoneinfo`.

mod calculator;
mod colors;
mod dev_tools;
mod rates;
mod timezones;

use flash_plugin::{Context, Item, Plugin};

use calculator::Calculator;
use colors::Colors;
use dev_tools::DevTools;
use timezones::Timezones;

const MAX_ANSWERS: usize = 16;

trait Engine {
    fn answers(&self, query: &str) -> Vec<Item>;
}

pub struct Answers {
    calculator: Calculator,
    timezones: Timezones,
}

pub fn plugin() -> Answers {
    Answers::new()
}

impl Answers {
    fn new() -> Self {
        Self {
            calculator: Calculator::default(),
            timezones: Timezones::new(),
        }
    }

    fn engines(&self) -> [&dyn Engine; 4] {
        [&self.calculator, &Colors, &self.timezones, &DevTools]
    }

    fn answers(&self, query: &str) -> Vec<Item> {
        let query = query.trim();
        let mut answers = match query.strip_prefix('=') {
            Some(expression) => self.calculator.answers(expression.trim()),
            None => self
                .engines()
                .iter()
                .flat_map(|engine| engine.answers(query))
                .collect(),
        };
        answers.truncate(MAX_ANSWERS);
        answers
    }
}

impl Plugin for Answers {
    fn id(&self) -> &'static str {
        "answers"
    }

    async fn on_start(&self, ctx: Context) {
        self.timezones.log_index(&ctx);
        self.calculator.start(ctx).await;
    }

    fn evaluate(&self, query: &str) -> Vec<Item> {
        self.answers(query)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn titles(answers: &[Item]) -> Vec<&str> {
        answers.iter().map(|answer| answer.title.as_str()).collect()
    }

    #[test]
    fn equals_marker_routes_to_the_calculator_only() {
        let answers = Answers::new();
        assert_eq!(titles(&answers.answers("= 10 * 10")), ["100"]);
        assert!(answers.answers("=").is_empty());
        assert!(answers.answers("= time").is_empty());
    }

    #[test]
    fn bare_input_reaches_every_engine() {
        let answers = Answers::new();
        assert_eq!(titles(&answers.answers("1+1")), ["2"]);
        assert_eq!(
            titles(&answers.answers("#ff8800")),
            ["#ff8800", "rgb(255, 136, 0)", "hsl(32, 100%, 50%)"]
        );
        let clocks = answers.answers("time in tokyo");
        assert_eq!(clocks.len(), 1, "{clocks:?}");
        assert!(clocks[0].title.ends_with("— Asia/Tokyo"), "{clocks:?}");
        assert!(answers.answers("Safari").is_empty());
        assert_eq!(answers.answers("uuid").len(), 1);
        assert_eq!(
            titles(&answers.answers("epoch 1700000000")),
            ["2023-11-14T22:13:20Z"]
        );
        assert_eq!(
            titles(&answers.answers("ts 1700000000000")),
            ["2023-11-14T22:13:20Z"]
        );
        assert_eq!(titles(&answers.answers("b64 hello")), ["aGVsbG8="]);
        assert_eq!(titles(&answers.answers("b64d aGVsbG8=")), ["hello"]);
        assert_eq!(titles(&answers.answers("urlenc a b")), ["a%20b"]);
        assert_eq!(titles(&answers.answers("urldec a%20b")), ["a b"]);
        assert!(answers.answers("= uuid").is_empty());
    }

    #[test]
    fn evaluate_answers_the_query() {
        let answers = Answers::new();
        assert_eq!(titles(&answers.evaluate("1+1")), ["2"]);
        assert!(answers.evaluate("Safari").is_empty());
    }
}
