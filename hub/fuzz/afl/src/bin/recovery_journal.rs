fn main() {
    afl::fuzz!(|data: &[u8]| harness::recovery_journal::recovery_journal(data));
}
