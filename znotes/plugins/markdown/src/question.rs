//! A question to the user that takes the place of another one. The second click of a double click comes when the next
//! question is already there: it is not an answer to that one.

use std::cell::Cell;
use std::time::{Duration, Instant};

/// How long a new question has to be there before it can be answered. As `READ` of page.js.
const READ: Duration = Duration::from_secs(1);

thread_local! {
    static AT_ONCE: Cell<bool> = const { Cell::new(false) };
}

/// Tests: this click comes at the moment when the question does. A busy Mac may run it a second later, and then it would
/// be an answer.
pub fn at_once(click: impl FnOnce()) {
    AT_ONCE.set(true);
    click();
    AT_ONCE.set(false);
}

/// The question of one place. `T`: what it says.
pub struct Question<T> {
    said: Option<T>,
    /// Since when it stands in the place of another one. `None`: it is the first here.
    since: Option<Instant>,
}

impl<T> Default for Question<T> {
    fn default() -> Self {
        Question { said: None, since: None }
    }
}

impl<T: PartialEq> Question<T> {
    /// The question that is shown from now on. The same one again is not new.
    pub fn show(&mut self, what: T, now: Instant) {
        if self.said.as_ref() == Some(&what) {
            return;
        }
        self.since = self.said.is_some().then_some(now);
        self.said = Some(what);
    }

    /// The user has had the time to read it.
    pub fn takes_answers(&self, now: Instant) -> bool {
        let passed = |since| if AT_ONCE.get() { Duration::ZERO } else { now.saturating_duration_since(since) };
        self.since.is_none_or(|s| passed(s) >= READ)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_new_question_waits_and_the_first_one_does_not() {
        let start = Instant::now();
        let after = |ms| start + Duration::from_millis(ms);
        let mut q = Question::default();
        q.show("a", start);
        assert!(q.takes_answers(start));
        q.show("b", after(100));
        for (ms, want) in [(100, false), (1099, false), (1100, true)] {
            assert_eq!(q.takes_answers(after(ms)), want, "{ms}");
        }
        q.show("b", after(1200));
        assert!(q.takes_answers(after(1200)), "it was there before");
        q.show("a", after(1300));
        assert!(!q.takes_answers(after(1300)));
    }

    #[test]
    fn a_click_at_once_is_not_late() {
        let start = Instant::now();
        let late = start + READ * 5;
        let mut q = Question::default();
        q.show("a", start);
        at_once(|| assert!(q.takes_answers(late), "the first question"));
        q.show("b", start);
        at_once(|| assert!(!q.takes_answers(late)));
        assert!(q.takes_answers(late), "only that click");
    }
}
