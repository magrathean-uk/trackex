fn main() {
    afl::fuzz!(|data: &[u8]| harness::ingest::ingest_overland(data));
}
