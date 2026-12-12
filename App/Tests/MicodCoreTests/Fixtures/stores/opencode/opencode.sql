-- opencode.db 中 micod 读取的三张表（真实建表语句），行数据来自 M0 实测会话
CREATE TABLE `session_v2` (
          `id` text PRIMARY KEY,
          `project_id` text NOT NULL,
          `workspace_id` text,
          `parent_id` text,
          `fork_session_id` text,
          `fork_boundary` text,
          `slug` text NOT NULL,
          `directory` text NOT NULL,
          `path` text,
          `title` text,
          `version` text NOT NULL,
          `share_url` text,
          `summary_additions` integer,
          `summary_deletions` integer,
          `summary_files` integer,
          `summary_diffs` text,
          `metadata` text,
          `cost` real DEFAULT 0 NOT NULL,
          `tokens_input` integer DEFAULT 0 NOT NULL,
          `tokens_output` integer DEFAULT 0 NOT NULL,
          `tokens_reasoning` integer DEFAULT 0 NOT NULL,
          `tokens_cache_read` integer DEFAULT 0 NOT NULL,
          `tokens_cache_write` integer DEFAULT 0 NOT NULL,
          `revert` text,
          `permission` text,
          `agent` text,
          `model` text,
          `time_created` integer NOT NULL,
          `time_updated` integer NOT NULL,
          `time_busy` integer,
          `time_idle` integer,
          `time_viewed` integer,
          `idle_outcome` text,
          `time_compacting` integer,
          `time_archived` integer,
          `time_suspended` integer,
          `resume_attempts` integer DEFAULT 0 NOT NULL,
          CONSTRAINT `fk_dummy` CHECK (1)
        );
CREATE TABLE `session_message` (
          `id` text PRIMARY KEY,
          `session_id` text NOT NULL,
          `type` text NOT NULL,
          `seq` integer NOT NULL,
          `time_created` integer NOT NULL,
          `time_updated` integer NOT NULL,
          `data` text NOT NULL,
          CONSTRAINT `fk_session_message_session_id_session_v2_id_fk` FOREIGN KEY (`session_id`) REFERENCES `session_v2`(`id`) ON DELETE CASCADE
        );
CREATE TABLE `session_part` (
          `message_id` text NOT NULL,
          `session_id` text NOT NULL,
          `ordinal` integer NOT NULL,
          `type` text NOT NULL,
          `call_id` text,
          `time_created` integer NOT NULL,
          `time_updated` integer NOT NULL,
          `data` text NOT NULL,
          CONSTRAINT `session_part_pk` PRIMARY KEY(`message_id`, `ordinal`),
          CONSTRAINT `fk_session_part_message_id_session_message_id_fk` FOREIGN KEY (`message_id`) REFERENCES `session_message`(`id`) ON DELETE CASCADE,
          CONSTRAINT `fk_session_part_session_id_session_v2_id_fk` FOREIGN KEY (`session_id`) REFERENCES `session_v2`(`id`) ON DELETE CASCADE
        );
INSERT INTO session_v2(id,project_id,parent_id,slug,directory,title,version,time_created,time_updated,time_archived) VALUES('ses_d9a031e7bffez5t30jJbQANq9L','85998a29e95071836b103ae9af3c734644ee8f34',NULL,'misty-comet','/tmp/micod-fixture/proj','Listing current directory files','2.5.1',1797007401354,1797007403447,NULL);
INSERT INTO session_v2(id,project_id,parent_id,slug,directory,title,version,time_created,time_updated,time_archived) VALUES('ses_fixturechild0000000000001','proj-fixture','ses_d9a031e7bffez5t30jJbQANq9L','child','/tmp/micod-fixture/proj','Child task','2.0.0',1797007404000,1797007405000,NULL);
INSERT INTO session_message(id,session_id,type,seq,time_created,time_updated,data) VALUES('msg_265fce18c001PK86NdYkbleZtX','ses_d9a031e7bffez5t30jJbQANq9L','user',4,1797007401497,1797007401497,'{"time":{"created":1797007401497},"text":"Run ls in the current directory with your shell tool and tell me the file names.\n","files":[]}');
INSERT INTO session_message(id,session_id,type,seq,time_created,time_updated,data) VALUES('msg_265fce21e001t070QH1rK4Hhf6','ses_d9a031e7bffez5t30jJbQANq9L','assistant',7,1797007401503,1797007402755,'{"time":{"created":1797007401503,"firstToken":1797007402596,"streamed":1797007402673,"completed":1797007402754},"agent":"build","model":{"id":"deepseek-v4.1-flash-1017","providerID":"alibaba-token-plan-cn"},"content":[],"finish":"tool-calls","rawFinish":"tool_calls","cost":0,"tokens":{"input":602,"output":37,"reasoning":2,"cache":{"read":9216,"write":0}}}');
INSERT INTO session_message(id,session_id,type,seq,time_created,time_updated,data) VALUES('msg_265fce70800132i5mb0JxjkAVQ','ses_d9a031e7bffez5t30jJbQANq9L','assistant',15,1797007402762,1797007403448,'{"time":{"created":1797007402762,"firstToken":1797007403418,"streamed":1797007403446,"completed":1797007403447},"agent":"build","model":{"id":"deepseek-v4.1-flash-1017","providerID":"alibaba-token-plan-cn"},"content":[],"finish":"stop","rawFinish":"stop","cost":0,"tokens":{"input":78,"output":11,"reasoning":2,"cache":{"read":9792,"write":0}}}');
INSERT INTO session_message(id,session_id,type,seq,time_created,time_updated,data) VALUES('msg_265fce9bb001ulVD3BKsf0uOpA','ses_d9a031e7bffez5t30jJbQANq9L','idle',21,1797007403451,1797007403452,'{"time":{"created":1797007403451},"outcome":"succeeded"}');
INSERT INTO session_message(id,session_id,type,seq,time_created,time_updated,data) VALUES('msg_fixture_synthetic','ses_d9a031e7bffez5t30jJbQANq9L','synthetic',90,1797007403500,1797007403500,'{"time": {"created": 1797007403500}, "text": "<system-update>Note: The user opened a file.</system-update>"}');
INSERT INTO session_message(id,session_id,type,seq,time_created,time_updated,data) VALUES('msg_fixture_child_user','ses_fixturechild0000000000001','user',0,1797007404000,1797007404000,'{"time": {"created": 1797007404000}, "text": "say hi", "files": []}');
INSERT INTO session_part(message_id,session_id,ordinal,type,call_id,time_created,time_updated,data) VALUES('msg_265fce21e001t070QH1rK4Hhf6','ses_d9a031e7bffez5t30jJbQANq9L',0,'tool','call_00_ET_AQNXCfAmsj3ghgInQpj44136',1797007402598,1797007402753,'{"type":"tool","id":"call_00_ET_AQNXCfAmsj3ghgInQpj44136","name":"shell","executed":false,"state":{"status":"completed","input":{"command":"ls"},"content":[{"type":"text","text":"a.txt\n"}],"metadata":{"status":"completed","truncated":false,"exit":0}},"time":{"created":1797007402598,"ran":1797007402672,"completed":1797007402753}}');
INSERT INTO session_part(message_id,session_id,ordinal,type,call_id,time_created,time_updated,data) VALUES('msg_265fce70800132i5mb0JxjkAVQ','ses_d9a031e7bffez5t30jJbQANq9L',0,'text',NULL,1797007403419,1797007403443,'{"type":"text","text":"The directory contains one file: `a.txt`"}');
INSERT INTO session_part(message_id,session_id,ordinal,type,call_id,time_created,time_updated,data) VALUES('msg_265fce70800132i5mb0JxjkAVQ','ses_d9a031e7bffez5t30jJbQANq9L',5,'reasoning',NULL,1797007403400,1797007403400,'{"type": "reasoning", "text": "Only one file, answer directly."}');
