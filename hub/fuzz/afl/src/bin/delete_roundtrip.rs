fn main() {
    afl::fuzz!(|data: &[u8]| harness::delete::delete_roundtrip(data));
}
