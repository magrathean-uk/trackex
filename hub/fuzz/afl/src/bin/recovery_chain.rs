fn main() {
    afl::fuzz!(|data: &[u8]| harness::recovery_chain::recovery_chain(data));
}
