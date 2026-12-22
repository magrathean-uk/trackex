fn main() {
    afl::fuzz!(|data: &[u8]| harness::ingest::timestamp(data));
}
