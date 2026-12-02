-- No automatic enrolment: an absent row holds legacy and new histories.
CREATE TABLE recovery_state (
    singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
    identity TEXT NOT NULL CHECK (length(identity) > 0),
    generation INTEGER NOT NULL CHECK (generation >= 0),
    revision INTEGER NOT NULL CHECK (revision >= 0),
    digest TEXT NOT NULL CHECK (length(digest) = 64)
) STRICT;
