//! Decisions for reconciling local and remote save revisions.

#[derive(Debug, PartialEq, Eq)]
pub enum Action {
    Nothing,
    Push,
    Pull,
    AskAboutDeletion,
    CompareSnapshots,
    UpToDate,
}

pub fn decide(local: bool, baseline: bool, remote: bool, local_changed: bool, remote_changed: bool) -> Action {
    match (local, baseline, remote) {
        (false, _, false) => Action::Nothing,
        (true, _, false) => Action::Push,
        (false, false, true) => Action::Pull,
        (false, true, true) => Action::AskAboutDeletion,
        (true, false, true) => Action::CompareSnapshots,
        (true, true, true) => match (local_changed, remote_changed) {
            (false, false) => Action::UpToDate,
            (true, false) => Action::Push,
            (false, true) => Action::Pull,
            (true, true) => Action::CompareSnapshots,
        },
    }
}

#[cfg(test)]
mod tests {
    use super::{decide, Action};

    #[test]
    fn follows_save_sync_decision_table() {
        let cases = [
            ((false, false, false, false, false), Action::Nothing),
            ((true, false, false, true, false), Action::Push),
            ((false, false, true, false, true), Action::Pull),
            ((false, true, true, false, false), Action::AskAboutDeletion),
            ((true, false, true, true, true), Action::CompareSnapshots),
            ((true, true, true, false, false), Action::UpToDate),
            ((true, true, true, true, false), Action::Push),
            ((true, true, true, false, true), Action::Pull),
            ((true, true, true, true, true), Action::CompareSnapshots),
        ];
        for ((local, baseline, remote, local_changed, remote_changed), expected) in cases {
            assert_eq!(decide(local, baseline, remote, local_changed, remote_changed), expected);
        }
    }
}
