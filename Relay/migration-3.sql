CREATE TABLE agent_hosts (
    device BLOB PRIMARY KEY REFERENCES devices(id) ON DELETE CASCADE,
    name TEXT NOT NULL, available TEXT NOT NULL, seen INTEGER NOT NULL
);
CREATE TABLE agent_priority (user_id INTEGER PRIMARY KEY, names TEXT NOT NULL);
CREATE TABLE agent_enabled (
    user_id INTEGER NOT NULL, repo_id INTEGER NOT NULL, PRIMARY KEY(user_id, repo_id)
);
CREATE TABLE agent_jobs (
    user_id INTEGER NOT NULL, repo_id INTEGER NOT NULL, number INTEGER NOT NULL,
    kind TEXT NOT NULL, created INTEGER NOT NULL DEFAULT (unixepoch()),
    owner BLOB, machine TEXT, reserved INTEGER, started INTEGER, result TEXT,
    PRIMARY KEY(user_id, repo_id, number)
);
