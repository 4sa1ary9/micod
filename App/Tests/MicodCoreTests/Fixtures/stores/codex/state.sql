-- threads 表的真实列（只保留 micod 用到的列）；rollout_path 里的 {CODEX_HOME} 由测试替换成 fixture 目录
CREATE TABLE threads (
    id TEXT PRIMARY KEY,
    rollout_path TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL,
    source TEXT NOT NULL,
    cwd TEXT NOT NULL,
    title TEXT NOT NULL,
    archived INTEGER NOT NULL DEFAULT 0,
    first_user_message TEXT NOT NULL DEFAULT '',
    created_at_ms INTEGER,
    updated_at_ms INTEGER,
    name TEXT,
    attached_thread_parent_id TEXT
);
INSERT INTO threads VALUES('01a265fc-8155-7363-b7f0-a548dd199c0f','{CODEX_HOME}/sessions/2026/12/12/rollout-2026-12-12T00-42-56-01a265fc-8155-7363-b7f0-a548dd199c0f.jsonl',1797007376,1797007390,'exec','/tmp/micod-fixture/proj','Run ls in the current directory and tell me the file names.',0,'Run ls in the current directory and tell me the file names.',1797007376726,1797007390100,NULL,NULL);
INSERT INTO threads VALUES('01a265fd-0000-7000-8000-00000000f1c0','{CODEX_HOME}/sessions/2026/12/12/rollout-missing-01a265fd-0000-7000-8000-00000000f1c0.jsonl',1797007380,1797007385,'{"subagent": {"thread_spawn": {"parent_thread_id": "01a265fc-8155-7363-b7f0-a548dd199c0f", "depth": 1, "agent_path": "/root/count", "agent_nickname": "Pascal", "agent_role": null}}}','/tmp/micod-fixture/proj','Count lines',0,'Count lines',1797007380000,1797007385000,'计数子任务',NULL);
