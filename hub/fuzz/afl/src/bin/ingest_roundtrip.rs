fn main() {
    afl::fuzz!(|data: &[u8]| harness::ingest::ingest_roundtrip(data));
}
