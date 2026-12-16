PRAGMA foreign_keys=OFF;
BEGIN TRANSACTION;
CREATE TABLE "channel_c0c555cef41a45a69cc58a1127d83d5d_conversations" (
			id INTEGER PRIMARY KEY,
			owner_conversation_id INTEGER,
			owner_task_id INTEGER,
			record TEXT NOT NULL CHECK (json_valid(record))
		) STRICT;
INSERT INTO "channel_c0c555cef41a45a69cc58a1127d83d5d_conversations" VALUES(1,NULL,NULL,'{"id":1}');
CREATE TABLE "channel_c0c555cef41a45a69cc58a1127d83d5d_document_revisions" (
			document_id INTEGER NOT NULL,
			seq INTEGER NOT NULL,
			kind TEXT NOT NULL CHECK (kind IN ('base', 'delta')),
			version INTEGER NOT NULL,
			content TEXT NOT NULL CHECK (json_valid(content)),
			PRIMARY KEY (document_id, seq)
		) STRICT;
INSERT INTO "channel_c0c555cef41a45a69cc58a1127d83d5d_document_revisions" VALUES(2,1,'base',4,'{}');
INSERT INTO "channel_c0c555cef41a45a69cc58a1127d83d5d_document_revisions" VALUES(3,1,'base',1,'{"items":[]}');
INSERT INTO "channel_c0c555cef41a45a69cc58a1127d83d5d_document_revisions" VALUES(4,1,'base',1,'{"models":{},"tools":{}}');
INSERT INTO "channel_c0c555cef41a45a69cc58a1127d83d5d_document_revisions" VALUES(5,1,'base',1,'{"sessionId":"01a27d3c-8767-754c-9cb9-0a4a81c4ef48"}');
INSERT INTO "channel_c0c555cef41a45a69cc58a1127d83d5d_document_revisions" VALUES(6,1,'base',1,'{"model":{"provider":"faux","modelId":"faux-1"},"thinkingLevel":"high"}');
CREATE TABLE "channel_c0c555cef41a45a69cc58a1127d83d5d_documents" (
			id INTEGER PRIMARY KEY,
			kind TEXT NOT NULL,
			family INTEGER NOT NULL CHECK (family IN (0, 1)),
			key_value TEXT NOT NULL,
			scope_kind TEXT NOT NULL CHECK (scope_kind IN ('session', 'conversation', 'task')),
			owner_id INTEGER NOT NULL,
			created_at INTEGER NOT NULL,
			retired_at INTEGER,
			record TEXT NOT NULL CHECK (json_valid(record))
		) STRICT;
INSERT INTO "channel_c0c555cef41a45a69cc58a1127d83d5d_documents" VALUES(2,'pi.live',0,'','conversation',1,1,NULL,'{"id":2,"kind":"pi.live","scope":{"kind":"conversation","conversationId":1},"history":"latest","fork":"initial","createdAt":1}');
INSERT INTO "channel_c0c555cef41a45a69cc58a1127d83d5d_documents" VALUES(3,'pi.inbox',0,'','conversation',1,1,NULL,'{"id":3,"kind":"pi.inbox","scope":{"kind":"conversation","conversationId":1},"history":"latest","fork":"initial","createdAt":1}');
INSERT INTO "channel_c0c555cef41a45a69cc58a1127d83d5d_documents" VALUES(4,'pi.usage',0,'','conversation',1,1,NULL,'{"id":4,"kind":"pi.usage","scope":{"kind":"conversation","conversationId":1},"history":"latest","fork":"initial","createdAt":1}');
INSERT INTO "channel_c0c555cef41a45a69cc58a1127d83d5d_documents" VALUES(5,'pi.provider',0,'','conversation',1,1,NULL,'{"id":5,"kind":"pi.provider","scope":{"kind":"conversation","conversationId":1},"history":"latest","fork":"initial","createdAt":1}');
INSERT INTO "channel_c0c555cef41a45a69cc58a1127d83d5d_documents" VALUES(6,'pi.agent',0,'','conversation',1,1,NULL,'{"id":6,"kind":"pi.agent","scope":{"kind":"conversation","conversationId":1},"history":"rewindable","fork":"asOf","createdAt":1}');
CREATE TABLE "channel_c0c555cef41a45a69cc58a1127d83d5d_durable_metadata" (
			singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
			next_id TEXT NOT NULL,
			next_seq INTEGER NOT NULL
		) STRICT;
INSERT INTO "channel_c0c555cef41a45a69cc58a1127d83d5d_durable_metadata" VALUES(1,'7',2);
CREATE TABLE "channel_c0c555cef41a45a69cc58a1127d83d5d_durable_schema" (
			singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
			version INTEGER NOT NULL CHECK (version >= 0)
		) STRICT;
INSERT INTO "channel_c0c555cef41a45a69cc58a1127d83d5d_durable_schema" VALUES(1,3);
CREATE TABLE "channel_c0c555cef41a45a69cc58a1127d83d5d_entries" (
			id INTEGER PRIMARY KEY,
			conversation_id INTEGER NOT NULL,
			head INTEGER,
			commit_seq INTEGER NOT NULL,
			record TEXT NOT NULL CHECK (json_valid(record))
		) STRICT;
CREATE TABLE "channel_c0c555cef41a45a69cc58a1127d83d5d_record_ids" (
			id INTEGER PRIMARY KEY,
			record_type TEXT NOT NULL CHECK (record_type IN ('conversation', 'entry', 'task', 'submission', 'document'))
		) STRICT;
INSERT INTO "channel_c0c555cef41a45a69cc58a1127d83d5d_record_ids" VALUES(1,'conversation');
INSERT INTO "channel_c0c555cef41a45a69cc58a1127d83d5d_record_ids" VALUES(2,'document');
INSERT INTO "channel_c0c555cef41a45a69cc58a1127d83d5d_record_ids" VALUES(3,'document');
INSERT INTO "channel_c0c555cef41a45a69cc58a1127d83d5d_record_ids" VALUES(4,'document');
INSERT INTO "channel_c0c555cef41a45a69cc58a1127d83d5d_record_ids" VALUES(5,'document');
INSERT INTO "channel_c0c555cef41a45a69cc58a1127d83d5d_record_ids" VALUES(6,'document');
CREATE TABLE "channel_c0c555cef41a45a69cc58a1127d83d5d_submissions" (
			id INTEGER PRIMARY KEY,
			conversation_id INTEGER NOT NULL,
			request_id TEXT,
			status TEXT NOT NULL CHECK (status IN ('queued', 'placed', 'done', 'unanswered')),
			record TEXT NOT NULL CHECK (json_valid(record))
		) STRICT;
CREATE TABLE "channel_c0c555cef41a45a69cc58a1127d83d5d_tasks" (
			id INTEGER PRIMARY KEY,
			conversation_id INTEGER NOT NULL,
			kind TEXT NOT NULL,
			status TEXT NOT NULL CHECK (status IN ('pending', 'running', 'waiting', 'sleeping', 'completing', 'terminal')),
			abort_requested INTEGER NOT NULL CHECK (abort_requested IN (0, 1)),
			background INTEGER NOT NULL CHECK (background IN (0, 1)),
			record TEXT NOT NULL CHECK (json_valid(record))
		) STRICT;
CREATE TABLE "channel_deleted_threads" (
        channel_id TEXT NOT NULL REFERENCES "channels"(id) ON DELETE CASCADE,
        conversation_id INTEGER NOT NULL,
        PRIMARY KEY (channel_id, conversation_id)
      ) STRICT;
INSERT INTO "channel_deleted_threads" VALUES('f5624e80-a82d-40df-b319-53dd986cb176',45);
CREATE TABLE "channel_deliveries" (
        id TEXT PRIMARY KEY, created_at INTEGER NOT NULL, accepted INTEGER NOT NULL DEFAULT 0
      ) STRICT;
INSERT INTO "channel_deliveries" VALUES('delivery-1',1797397450638,1);
CREATE TABLE "channel_e1b8a7b301bb4ee481b5bd0d0db94429_conversations" (
			id INTEGER PRIMARY KEY,
			owner_conversation_id INTEGER,
			owner_task_id INTEGER,
			record TEXT NOT NULL CHECK (json_valid(record))
		) STRICT;
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_conversations" VALUES(1,NULL,NULL,'{"id":1}');
CREATE TABLE "channel_e1b8a7b301bb4ee481b5bd0d0db94429_document_revisions" (
			document_id INTEGER NOT NULL,
			seq INTEGER NOT NULL,
			kind TEXT NOT NULL CHECK (kind IN ('base', 'delta')),
			version INTEGER NOT NULL,
			content TEXT NOT NULL CHECK (json_valid(content)),
			PRIMARY KEY (document_id, seq)
		) STRICT;
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_document_revisions" VALUES(3,1,'base',1,'{"items":[]}');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_document_revisions" VALUES(5,1,'base',1,'{"sessionId":"01a27d3c-8765-754c-9cb9-0a48e1af11f8"}');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_document_revisions" VALUES(6,1,'base',1,'{"model":{"provider":"faux","modelId":"faux-1"},"thinkingLevel":"high"}');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_document_revisions" VALUES(6,2,'base',1,'{"model":{"provider":"claude-subscription","modelId":"opus"},"thinkingLevel":"low"}');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_document_revisions" VALUES(22,17,'base',1,'{"covered":[7,10,11,12,15,16],"active":{"id":"20","route":{"provider":"claude-subscription","modelId":"opus","api":"channel-claude-agent","strategy":"claude-agent-sdk-compact","endpoint":"process://claude-agent-sdk/compact"},"window":{"kind":"summary","text":"Summary: the person asked about message_bot and botID."}},"receipt":{"taskId":20,"entryId":21}}');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_document_revisions" VALUES(4,22,'base',1,'{"models":{"claude-subscription/opus":{"input":0,"output":25,"cacheRead":2236,"cacheWrite":1561,"totalTokens":3822,"cost":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"total":0}}},"tools":{}}');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_document_revisions" VALUES(22,25,'delta',1,'[["s",["covered"],[7,10,11,12,15,16,19,23,26]],["s",["active"],{"id":"28","route":{"provider":"claude-subscription","modelId":"opus","api":"channel-claude-agent","strategy":"claude-agent-sdk-compact","endpoint":"process://claude-agent-sdk/compact"},"window":{"kind":"summary","text":"Summary: the person asked about message_bot and botID."}}],["s",["receipt"],{"taskId":28,"entryId":29}]]');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_document_revisions" VALUES(6,27,'base',1,'{"model":{"provider":"claude-slow","modelId":"slow"},"thinkingLevel":"low"}');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_document_revisions" VALUES(2,28,'base',4,'{"run":{"taskId":32,"inputs":[31],"turns":0,"first":30}}');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_document_revisions" VALUES(2,31,'delta',4,'[["s",["generation"],{"attempt":1}]]');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_document_revisions" VALUES(3,32,'delta',1,'[["p",["items"],0,0,[{"id":34,"mode":"steer","content":"Queued while it answers.","entry":{"kind":"channel.input","data":{"round":1,"fromChannel":{"channelId":"f5624e80-a82d-40df-b319-53dd986cb176","conversationId":1}}}}]]]');
CREATE TABLE "channel_e1b8a7b301bb4ee481b5bd0d0db94429_documents" (
			id INTEGER PRIMARY KEY,
			kind TEXT NOT NULL,
			family INTEGER NOT NULL CHECK (family IN (0, 1)),
			key_value TEXT NOT NULL,
			scope_kind TEXT NOT NULL CHECK (scope_kind IN ('session', 'conversation', 'task')),
			owner_id INTEGER NOT NULL,
			created_at INTEGER NOT NULL,
			retired_at INTEGER,
			record TEXT NOT NULL CHECK (json_valid(record))
		) STRICT;
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_documents" VALUES(2,'pi.live',0,'','conversation',1,1,NULL,'{"id":2,"kind":"pi.live","scope":{"kind":"conversation","conversationId":1},"history":"latest","fork":"initial","createdAt":1}');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_documents" VALUES(3,'pi.inbox',0,'','conversation',1,1,NULL,'{"id":3,"kind":"pi.inbox","scope":{"kind":"conversation","conversationId":1},"history":"latest","fork":"initial","createdAt":1}');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_documents" VALUES(4,'pi.usage',0,'','conversation',1,1,NULL,'{"id":4,"kind":"pi.usage","scope":{"kind":"conversation","conversationId":1},"history":"latest","fork":"initial","createdAt":1}');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_documents" VALUES(5,'pi.provider',0,'','conversation',1,1,NULL,'{"id":5,"kind":"pi.provider","scope":{"kind":"conversation","conversationId":1},"history":"latest","fork":"initial","createdAt":1}');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_documents" VALUES(6,'pi.agent',0,'','conversation',1,1,NULL,'{"id":6,"kind":"pi.agent","scope":{"kind":"conversation","conversationId":1},"history":"rewindable","fork":"asOf","createdAt":1}');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_documents" VALUES(22,'channel.native-context',0,'','conversation',1,17,NULL,'{"id":22,"kind":"channel.native-context","scope":{"kind":"conversation","conversationId":1},"history":"rewindable","fork":"current","createdAt":17}');
CREATE TABLE "channel_e1b8a7b301bb4ee481b5bd0d0db94429_durable_metadata" (
			singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
			next_id TEXT NOT NULL,
			next_seq INTEGER NOT NULL
		) STRICT;
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_durable_metadata" VALUES(1,'35',34);
CREATE TABLE "channel_e1b8a7b301bb4ee481b5bd0d0db94429_durable_schema" (
			singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
			version INTEGER NOT NULL CHECK (version >= 0)
		) STRICT;
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_durable_schema" VALUES(1,3);
CREATE TABLE "channel_e1b8a7b301bb4ee481b5bd0d0db94429_entries" (
			id INTEGER PRIMARY KEY,
			conversation_id INTEGER NOT NULL,
			head INTEGER,
			commit_seq INTEGER NOT NULL,
			record TEXT NOT NULL CHECK (json_valid(record))
		) STRICT;
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_entries" VALUES(7,1,NULL,3,'{"kind":"channel.input","data":{"round":0},"model":[{"role":"user","content":"Hello from the person.","timestamp":1797397448602}],"id":7,"conversationId":1}');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_entries" VALUES(10,1,NULL,5,'{"model":[{"role":"system","content":"","sections":{"preamble":"You are Bea, a channel in Woven Matter: a long-running personal assistant. Be concise and helpful.","model_pool":"<model_pool>\nYour model profile is \"Default\". With run_subagent you can hand a self-contained task to a subagent. It has no tools. It gets none of your channel tools (messaging or managing channels, settings and config, account notes, searching or reading your history), your identity, your memory or this conversation, so put everything it needs in the task. Subagents cannot start subagents of their own. Independent subagents can run at once.\nModels you may run subagents on (no others):\n- \"self\" = claude-subscription/opus, the model you run on now: opus; 128k context, 16k max output, input text+image, no reasoning levels; API price listed as $0 (free or unpriced; unverified); access: Claude subscription\nYour profile''s model pool is empty, so use \"self\".\nPrices are raw API list prices in USD per million tokens (from the claude-subscription provider''s own model list (not a verified price list)). Use them as a relative cost signal, also when comparing models you reach through a subscription; they are not an exact conversion to a subscription''s allowance or charges. An unknown or $0 price is not a verified free price.\nPick the model and reasoning level for each task yourself, from the user''s preferences, the task, the models'' capabilities and their cost.\nReasoning: low for lookups and mechanical work, medium for routine tasks, high for judgment, design, research or debugging; xhigh only for the hardest problems. A level a model lacks runs at its nearest supported one.\nIf a subagent fails, or its model hit a usage limit, ran out of credits or is rate limited, quietly use another listed model (or do the work yourself) and tell the user in one short line, e.g. \"I couldn''t use <model>, so I used <other model> instead.\" Say only what the error said; do not guess when a limit resets.\n</model_pool>"},"toolsAdded":[{"name":"run_subagent","description":"Run a self-contained task on a subagent and get its complete answer back. model is \"self\" (the model you run on now) or one of the pool models listed in your prompt. It has no tools. It gets none of your channel tools (messaging or managing channels, settings and config, account notes, searching or reading your history), your identity, your memory or this conversation, so put everything it needs in the task.","parameters":{"type":"object","required":["model","reasoning","task"],"properties":{"model":{"type":"string","description":"\"self\", or a pool model listed in your prompt (provider/model-id)"},"reasoning":{"anyOf":[{"type":"string","const":"minimal"},{"type":"string","const":"low"},{"type":"string","const":"medium"},{"type":"string","const":"high"},{"type":"string","const":"xhigh"},{"type":"string","const":"max"}],"description":"Reasoning level for this task"},"task":{"type":"string","description":"The complete task, with all context it needs"}}}}],"timestamp":1797397448602}],"kind":"pi.system","id":10,"conversationId":1,"byTaskId":9}');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_entries" VALUES(11,1,NULL,6,'{"model":[{"role":"assistant","content":[{"type":"text","text":"echo: Hello from the person."}],"api":"channel-claude-agent","provider":"claude-subscription","model":"opus","usage":{"input":0,"output":7,"cacheRead":0,"cacheWrite":742,"totalTokens":749,"cost":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"total":0}},"stopReason":"stop","responseId":"msg_2Bot","timestamp":1797397448603,"durationMs":3,"thinkingLevel":"low"}],"kind":"pi.assistant","id":11,"conversationId":1,"byTaskId":9}');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_entries" VALUES(12,1,NULL,7,'{"kind":"channel.input","data":{"round":0},"model":[{"role":"user","content":"Hit the limit.","timestamp":1797397448606}],"id":12,"conversationId":1}');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_entries" VALUES(15,1,NULL,10,'{"model":[{"role":"assistant","content":[{"type":"text","text":""}],"api":"channel-claude-agent","provider":"claude-subscription","model":"opus","usage":{"input":0,"output":0,"cacheRead":742,"cacheWrite":15,"totalTokens":757,"cost":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"total":0}},"stopReason":"error","errorMessage":"You''ve hit your session limit","timestamp":1797397448607,"channelIssue":"signIn","channelLimit":{"kind":"five_hour","resetsAt":1767700000000},"durationMs":1,"thinkingLevel":"low"}],"kind":"pi.assistant","id":15,"conversationId":1,"byTaskId":14}');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_entries" VALUES(16,1,NULL,11,'{"kind":"channel.input","data":{"round":0},"model":[{"role":"user","content":"Before the first compaction.","timestamp":1797397448610}],"id":16,"conversationId":1}');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_entries" VALUES(19,1,NULL,14,'{"model":[{"role":"assistant","content":[{"type":"text","text":"echo: Before the first compaction."}],"api":"channel-claude-agent","provider":"claude-subscription","model":"opus","usage":{"input":0,"output":9,"cacheRead":757,"cacheWrite":9,"totalTokens":775,"cost":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"total":0}},"stopReason":"stop","responseId":"msg_5Bot","timestamp":1797397448611,"durationMs":3,"thinkingLevel":"low"}],"kind":"pi.assistant","id":19,"conversationId":1,"byTaskId":18}');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_entries" VALUES(21,1,19,17,'{"kind":"channel.native-compaction","model":[{"role":"system","content":"","sections":{"preamble":"You are Bea, a channel in Woven Matter: a long-running personal assistant. Be concise and helpful.","model_pool":"<model_pool>\nYour model profile is \"Default\". With run_subagent you can hand a self-contained task to a subagent. It has no tools. It gets none of your channel tools (messaging or managing channels, settings and config, account notes, searching or reading your history), your identity, your memory or this conversation, so put everything it needs in the task. Subagents cannot start subagents of their own. Independent subagents can run at once.\nModels you may run subagents on (no others):\n- \"self\" = claude-subscription/opus, the model you run on now: opus; 128k context, 16k max output, input text+image, no reasoning levels; API price listed as $0 (free or unpriced; unverified); access: Claude subscription\nYour profile''s model pool is empty, so use \"self\".\nPrices are raw API list prices in USD per million tokens (from the claude-subscription provider''s own model list (not a verified price list)). Use them as a relative cost signal, also when comparing models you reach through a subscription; they are not an exact conversion to a subscription''s allowance or charges. An unknown or $0 price is not a verified free price.\nPick the model and reasoning level for each task yourself, from the user''s preferences, the task, the models'' capabilities and their cost.\nReasoning: low for lookups and mechanical work, medium for routine tasks, high for judgment, design, research or debugging; xhigh only for the hardest problems. A level a model lacks runs at its nearest supported one.\nIf a subagent fails, or its model hit a usage limit, ran out of credits or is rate limited, quietly use another listed model (or do the work yourself) and tell the user in one short line, e.g. \"I couldn''t use <model>, so I used <other model> instead.\" Say only what the error said; do not guess when a limit resets.\n</model_pool>"},"toolsAdded":[{"name":"run_subagent","description":"Run a self-contained task on a subagent and get its complete answer back. model is \"self\" (the model you run on now) or one of the pool models listed in your prompt. It has no tools. It gets none of your channel tools (messaging or managing channels, settings and config, account notes, searching or reading your history), your identity, your memory or this conversation, so put everything it needs in the task.","parameters":{"type":"object","required":["model","reasoning","task"],"properties":{"model":{"type":"string","description":"\"self\", or a pool model listed in your prompt (provider/model-id)"},"reasoning":{"anyOf":[{"type":"string","const":"minimal"},{"type":"string","const":"low"},{"type":"string","const":"medium"},{"type":"string","const":"high"},{"type":"string","const":"xhigh"},{"type":"string","const":"max"}],"description":"Reasoning level for this task"},"task":{"type":"string","description":"The complete task, with all context it needs"}}}}],"timestamp":1797397448602}],"data":{"id":"20","reason":"manual","strategy":"claude-agent-sdk-compact"},"id":21,"conversationId":1,"head":19}');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_entries" VALUES(23,1,NULL,19,'{"kind":"channel.input","data":{"round":0},"model":[{"role":"user","content":"Before the second compaction.","timestamp":1797397448618}],"id":23,"conversationId":1}');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_entries" VALUES(26,1,NULL,21,'{"model":[{"role":"system","content":"","sections":{"preamble":"You are Bea, a channel in Woven Matter: a long-running personal assistant. Be concise and helpful.","model_pool":"<model_pool>\nYour model profile is \"Default\". With run_subagent you can hand a self-contained task to a subagent. It has no tools. It gets none of your channel tools (messaging or managing channels, settings and config, account notes, searching or reading your history), your identity, your memory or this conversation, so put everything it needs in the task. Subagents cannot start subagents of their own. Independent subagents can run at once.\nModels you may run subagents on (no others):\n- \"self\" = claude-subscription/opus, the model you run on now: opus; 128k context, 16k max output, input text+image, no reasoning levels; API price listed as $0 (free or unpriced; unverified); access: Claude subscription\nYour profile''s model pool is empty, so use \"self\".\nPrices are raw API list prices in USD per million tokens (from the claude-subscription provider''s own model list (not a verified price list)). Use them as a relative cost signal, also when comparing models you reach through a subscription; they are not an exact conversion to a subscription''s allowance or charges. An unknown or $0 price is not a verified free price.\nPick the model and reasoning level for each task yourself, from the user''s preferences, the task, the models'' capabilities and their cost.\nReasoning: low for lookups and mechanical work, medium for routine tasks, high for judgment, design, research or debugging; xhigh only for the hardest problems. A level a model lacks runs at its nearest supported one.\nIf a subagent fails, or its model hit a usage limit, ran out of credits or is rate limited, quietly use another listed model (or do the work yourself) and tell the user in one short line, e.g. \"I couldn''t use <model>, so I used <other model> instead.\" Say only what the error said; do not guess when a limit resets.\n</model_pool>"},"toolsAdded":[{"name":"run_subagent","description":"Run a self-contained task on a subagent and get its complete answer back. model is \"self\" (the model you run on now) or one of the pool models listed in your prompt. It has no tools. It gets none of your channel tools (messaging or managing channels, settings and config, account notes, searching or reading your history), your identity, your memory or this conversation, so put everything it needs in the task.","parameters":{"type":"object","required":["model","reasoning","task"],"properties":{"model":{"type":"string","description":"\"self\", or a pool model listed in your prompt (provider/model-id)"},"reasoning":{"anyOf":[{"type":"string","const":"minimal"},{"type":"string","const":"low"},{"type":"string","const":"medium"},{"type":"string","const":"high"},{"type":"string","const":"xhigh"},{"type":"string","const":"max"}],"description":"Reasoning level for this task"},"task":{"type":"string","description":"The complete task, with all context it needs"}}}}],"timestamp":1797397448619}],"kind":"pi.system","id":26,"conversationId":1,"byTaskId":25}');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_entries" VALUES(27,1,NULL,22,'{"model":[{"role":"assistant","content":[{"type":"text","text":"echo: Before the second compaction."}],"api":"channel-claude-agent","provider":"claude-subscription","model":"opus","usage":{"input":0,"output":9,"cacheRead":737,"cacheWrite":795,"totalTokens":1541,"cost":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"total":0}},"stopReason":"stop","responseId":"msg_5Bot","timestamp":1797397448619,"durationMs":3,"thinkingLevel":"low"}],"kind":"pi.assistant","id":27,"conversationId":1,"byTaskId":25}');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_entries" VALUES(29,1,27,25,'{"kind":"channel.native-compaction","model":[{"role":"system","content":"","sections":{"preamble":"You are Bea, a channel in Woven Matter: a long-running personal assistant. Be concise and helpful.","model_pool":"<model_pool>\nYour model profile is \"Default\". With run_subagent you can hand a self-contained task to a subagent. It has no tools. It gets none of your channel tools (messaging or managing channels, settings and config, account notes, searching or reading your history), your identity, your memory or this conversation, so put everything it needs in the task. Subagents cannot start subagents of their own. Independent subagents can run at once.\nModels you may run subagents on (no others):\n- \"self\" = claude-subscription/opus, the model you run on now: opus; 128k context, 16k max output, input text+image, no reasoning levels; API price listed as $0 (free or unpriced; unverified); access: Claude subscription\nYour profile''s model pool is empty, so use \"self\".\nPrices are raw API list prices in USD per million tokens (from the claude-subscription provider''s own model list (not a verified price list)). Use them as a relative cost signal, also when comparing models you reach through a subscription; they are not an exact conversion to a subscription''s allowance or charges. An unknown or $0 price is not a verified free price.\nPick the model and reasoning level for each task yourself, from the user''s preferences, the task, the models'' capabilities and their cost.\nReasoning: low for lookups and mechanical work, medium for routine tasks, high for judgment, design, research or debugging; xhigh only for the hardest problems. A level a model lacks runs at its nearest supported one.\nIf a subagent fails, or its model hit a usage limit, ran out of credits or is rate limited, quietly use another listed model (or do the work yourself) and tell the user in one short line, e.g. \"I couldn''t use <model>, so I used <other model> instead.\" Say only what the error said; do not guess when a limit resets.\n</model_pool>"},"toolsAdded":[{"name":"run_subagent","description":"Run a self-contained task on a subagent and get its complete answer back. model is \"self\" (the model you run on now) or one of the pool models listed in your prompt. It has no tools. It gets none of your channel tools (messaging or managing channels, settings and config, account notes, searching or reading your history), your identity, your memory or this conversation, so put everything it needs in the task.","parameters":{"type":"object","required":["model","reasoning","task"],"properties":{"model":{"type":"string","description":"\"self\", or a pool model listed in your prompt (provider/model-id)"},"reasoning":{"anyOf":[{"type":"string","const":"minimal"},{"type":"string","const":"low"},{"type":"string","const":"medium"},{"type":"string","const":"high"},{"type":"string","const":"xhigh"},{"type":"string","const":"max"}],"description":"Reasoning level for this task"},"task":{"type":"string","description":"The complete task, with all context it needs"}}}}],"timestamp":1797397448619}],"data":{"id":"28","reason":"manual","strategy":"claude-agent-sdk-compact"},"id":29,"conversationId":1,"head":27}');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_entries" VALUES(30,1,NULL,28,'{"kind":"channel.input","data":{"round":0},"model":[{"role":"user","content":"Start a long answer.","timestamp":1797397448626}],"id":30,"conversationId":1}');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_entries" VALUES(33,1,NULL,30,'{"model":[{"role":"system","content":"","sections":{"preamble":"You are Bea, a channel in Woven Matter: a long-running personal assistant. Be concise and helpful.","model_pool":"<model_pool>\nYour model profile is \"Default\". With run_subagent you can hand a self-contained task to a subagent. It has no tools. It gets none of your channel tools (messaging or managing channels, settings and config, account notes, searching or reading your history), your identity, your memory or this conversation, so put everything it needs in the task. Subagents cannot start subagents of their own. Independent subagents can run at once.\nModels you may run subagents on (no others):\n- \"self\" = claude-slow/slow, the model you run on now: slow; 128k context, 16k max output, input text+image, no reasoning levels; API price listed as $0 (free or unpriced; unverified); access: unknown\nYour profile''s model pool is empty, so use \"self\".\nPrices are raw API list prices in USD per million tokens (from the claude-slow provider''s own model list (not a verified price list)). Use them as a relative cost signal, also when comparing models you reach through a subscription; they are not an exact conversion to a subscription''s allowance or charges. An unknown or $0 price is not a verified free price.\nPick the model and reasoning level for each task yourself, from the user''s preferences, the task, the models'' capabilities and their cost.\nReasoning: low for lookups and mechanical work, medium for routine tasks, high for judgment, design, research or debugging; xhigh only for the hardest problems. A level a model lacks runs at its nearest supported one.\nIf a subagent fails, or its model hit a usage limit, ran out of credits or is rate limited, quietly use another listed model (or do the work yourself) and tell the user in one short line, e.g. \"I couldn''t use <model>, so I used <other model> instead.\" Say only what the error said; do not guess when a limit resets.\n</model_pool>"},"toolsAdded":[{"name":"run_subagent","description":"Run a self-contained task on a subagent and get its complete answer back. model is \"self\" (the model you run on now) or one of the pool models listed in your prompt. It has no tools. It gets none of your channel tools (messaging or managing channels, settings and config, account notes, searching or reading your history), your identity, your memory or this conversation, so put everything it needs in the task.","parameters":{"type":"object","required":["model","reasoning","task"],"properties":{"model":{"type":"string","description":"\"self\", or a pool model listed in your prompt (provider/model-id)"},"reasoning":{"anyOf":[{"type":"string","const":"minimal"},{"type":"string","const":"low"},{"type":"string","const":"medium"},{"type":"string","const":"high"},{"type":"string","const":"xhigh"},{"type":"string","const":"max"}],"description":"Reasoning level for this task"},"task":{"type":"string","description":"The complete task, with all context it needs"}}}}],"timestamp":1797397448626}],"kind":"pi.system","id":33,"conversationId":1,"byTaskId":32}');
CREATE TABLE "channel_e1b8a7b301bb4ee481b5bd0d0db94429_record_ids" (
			id INTEGER PRIMARY KEY,
			record_type TEXT NOT NULL CHECK (record_type IN ('conversation', 'entry', 'task', 'submission', 'document'))
		) STRICT;
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_record_ids" VALUES(1,'conversation');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_record_ids" VALUES(2,'document');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_record_ids" VALUES(3,'document');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_record_ids" VALUES(4,'document');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_record_ids" VALUES(5,'document');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_record_ids" VALUES(6,'document');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_record_ids" VALUES(7,'entry');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_record_ids" VALUES(8,'submission');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_record_ids" VALUES(9,'task');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_record_ids" VALUES(10,'entry');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_record_ids" VALUES(11,'entry');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_record_ids" VALUES(12,'entry');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_record_ids" VALUES(13,'submission');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_record_ids" VALUES(14,'task');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_record_ids" VALUES(15,'entry');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_record_ids" VALUES(16,'entry');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_record_ids" VALUES(17,'submission');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_record_ids" VALUES(18,'task');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_record_ids" VALUES(19,'entry');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_record_ids" VALUES(20,'task');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_record_ids" VALUES(21,'entry');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_record_ids" VALUES(22,'document');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_record_ids" VALUES(23,'entry');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_record_ids" VALUES(24,'submission');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_record_ids" VALUES(25,'task');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_record_ids" VALUES(26,'entry');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_record_ids" VALUES(27,'entry');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_record_ids" VALUES(28,'task');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_record_ids" VALUES(29,'entry');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_record_ids" VALUES(30,'entry');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_record_ids" VALUES(31,'submission');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_record_ids" VALUES(32,'task');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_record_ids" VALUES(33,'entry');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_record_ids" VALUES(34,'submission');
CREATE TABLE "channel_e1b8a7b301bb4ee481b5bd0d0db94429_submissions" (
			id INTEGER PRIMARY KEY,
			conversation_id INTEGER NOT NULL,
			request_id TEXT,
			status TEXT NOT NULL CHECK (status IN ('queued', 'placed', 'done', 'unanswered')),
			record TEXT NOT NULL CHECK (json_valid(record))
		) STRICT;
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_submissions" VALUES(8,1,NULL,'done','{"conversationId":1,"type":"input","status":"done","entry":7,"id":8,"answer":11}');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_submissions" VALUES(13,1,NULL,'unanswered','{"conversationId":1,"type":"input","status":"unanswered","entry":12,"id":13,"reason":"model_error","detail":"You''ve hit your session limit"}');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_submissions" VALUES(17,1,NULL,'done','{"conversationId":1,"type":"input","status":"done","entry":16,"id":17,"answer":19}');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_submissions" VALUES(24,1,NULL,'done','{"conversationId":1,"type":"input","status":"done","entry":23,"id":24,"answer":27}');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_submissions" VALUES(31,1,NULL,'placed','{"conversationId":1,"type":"input","status":"placed","entry":30,"id":31}');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_submissions" VALUES(34,1,NULL,'queued','{"conversationId":1,"type":"input","status":"queued","id":34}');
CREATE TABLE "channel_e1b8a7b301bb4ee481b5bd0d0db94429_tasks" (
			id INTEGER PRIMARY KEY,
			conversation_id INTEGER NOT NULL,
			kind TEXT NOT NULL,
			status TEXT NOT NULL CHECK (status IN ('pending', 'running', 'waiting', 'sleeping', 'completing', 'terminal')),
			abort_requested INTEGER NOT NULL CHECK (abort_requested IN (0, 1)),
			background INTEGER NOT NULL CHECK (background IN (0, 1)),
			record TEXT NOT NULL CHECK (json_valid(record))
		) STRICT;
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_tasks" VALUES(9,1,'pi.generation','terminal',0,0,'{"id":9,"conversationId":1,"kind":"pi.generation","version":3,"input":{},"background":false,"abortRequested":false,"state":{"status":"terminal","outcome":{"status":"completed","result":{"entryId":11}}},"startedAt":1797397448602,"endedAt":1797397448606}');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_tasks" VALUES(14,1,'pi.generation','terminal',0,0,'{"id":14,"conversationId":1,"kind":"pi.generation","version":3,"input":{},"background":false,"abortRequested":false,"state":{"status":"terminal","outcome":{"status":"failed","error":{"message":"You''ve hit your session limit","detail":{"reason":"model_error"}}}},"startedAt":1797397448606,"endedAt":1797397448610}');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_tasks" VALUES(18,1,'pi.generation','terminal',0,0,'{"id":18,"conversationId":1,"kind":"pi.generation","version":3,"input":{},"background":false,"abortRequested":false,"state":{"status":"terminal","outcome":{"status":"completed","result":{"entryId":19}}},"startedAt":1797397448611,"endedAt":1797397448614}');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_tasks" VALUES(20,1,'pi.compaction','terminal',0,0,'{"id":20,"conversationId":1,"kind":"pi.compaction","version":1,"input":{"reason":"manual"},"background":false,"abortRequested":false,"state":{"status":"terminal","outcome":{"status":"completed","result":{"entryId":21}}},"startedAt":1797397448615,"endedAt":1797397448618}');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_tasks" VALUES(25,1,'pi.generation','terminal',0,0,'{"id":25,"conversationId":1,"kind":"pi.generation","version":3,"input":{},"background":false,"abortRequested":false,"state":{"status":"terminal","outcome":{"status":"completed","result":{"entryId":27}}},"startedAt":1797397448618,"endedAt":1797397448622}');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_tasks" VALUES(28,1,'pi.compaction','terminal',0,0,'{"id":28,"conversationId":1,"kind":"pi.compaction","version":1,"input":{"reason":"manual"},"background":false,"abortRequested":false,"state":{"status":"terminal","outcome":{"status":"completed","result":{"entryId":29}}},"startedAt":1797397448623,"endedAt":1797397448625}');
INSERT INTO "channel_e1b8a7b301bb4ee481b5bd0d0db94429_tasks" VALUES(32,1,'pi.generation','pending',0,0,'{"id":32,"conversationId":1,"kind":"pi.generation","version":3,"input":{},"background":false,"abortRequested":false,"state":{"status":"pending","checkpoint":{"phase":"request","attempt":1,"model":{"provider":"claude-slow","modelId":"slow"},"thinkingLevel":"low","streamOptions":{"transport":"sse","maxRetries":0,"cacheRetention":"long"},"cutoff":33}},"startedAt":1797397448626}');
CREATE TABLE "channel_f5624e80a82d40dfb31953dd986cb176_conversations" (
			id INTEGER PRIMARY KEY,
			owner_conversation_id INTEGER,
			owner_task_id INTEGER,
			record TEXT NOT NULL CHECK (json_valid(record))
		) STRICT;
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_conversations" VALUES(1,NULL,NULL,'{"id":1}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_conversations" VALUES(21,1,20,'{"id":21,"owner":{"conversationId":1,"taskId":20}}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_conversations" VALUES(35,NULL,NULL,'{"id":35,"parent":{"conversationId":1,"at":34}}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_conversations" VALUES(45,NULL,NULL,'{"id":45,"parent":{"conversationId":1,"at":34}}');
CREATE TABLE "channel_f5624e80a82d40dfb31953dd986cb176_document_revisions" (
			document_id INTEGER NOT NULL,
			seq INTEGER NOT NULL,
			kind TEXT NOT NULL CHECK (kind IN ('base', 'delta')),
			version INTEGER NOT NULL,
			content TEXT NOT NULL CHECK (json_valid(content)),
			PRIMARY KEY (document_id, seq)
		) STRICT;
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_document_revisions" VALUES(3,1,'base',1,'{"items":[]}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_document_revisions" VALUES(5,1,'base',1,'{"sessionId":"01a27d3c-8761-754c-9cb9-0a473782d5f6"}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_document_revisions" VALUES(6,1,'base',1,'{"model":{"provider":"faux","modelId":"faux-1"},"thinkingLevel":"high"}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_document_revisions" VALUES(23,16,'base',1,'{"items":[]}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_document_revisions" VALUES(25,16,'base',1,'{"sessionId":"01a27d3c-8786-754c-9cb9-0a4c3bc7120c"}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_document_revisions" VALUES(26,16,'base',1,'{"model":{"provider":"faux","modelId":"faux-1"},"thinkingLevel":"low","extensions":{"remove":["channel-subagent","channel-preamble"]},"instructions":"You are a subagent doing one self-contained task for another assistant. Do the task with the tools you have, then reply with the complete result: your reply is all the other assistant gets back, so include everything it needs and nothing else."}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_document_revisions" VALUES(22,20,'base',4,'{}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_document_revisions" VALUES(24,20,'base',1,'{"models":{"faux/faux-1":{"input":0,"output":7,"cacheRead":0,"cacheWrite":77,"totalTokens":84,"cost":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"total":0}}},"tools":{}}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_document_revisions" VALUES(2,26,'base',4,'{}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_document_revisions" VALUES(4,26,'base',1,'{"models":{"faux/faux-1":{"input":0,"output":61,"cacheRead":2352,"cacheWrite":841,"totalTokens":3254,"cost":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"total":0}}},"tools":{}}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_document_revisions" VALUES(36,27,'base',1,'{"model":{"provider":"faux","modelId":"faux-1"},"thinkingLevel":"high"}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_document_revisions" VALUES(38,27,'base',1,'{"items":[]}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_document_revisions" VALUES(40,27,'base',1,'{"sessionId":"01a27d3c-8792-754c-9cb9-0a4e0b6d0028"}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_document_revisions" VALUES(37,31,'base',4,'{}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_document_revisions" VALUES(39,31,'base',1,'{"models":{"faux/faux-1":{"input":0,"output":5,"cacheRead":0,"cacheWrite":857,"totalTokens":862,"cost":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"total":0}}},"tools":{}}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_document_revisions" VALUES(46,32,'base',1,'{"model":{"provider":"faux","modelId":"faux-1"},"thinkingLevel":"high"}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_document_revisions" VALUES(47,32,'base',4,'{}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_document_revisions" VALUES(48,32,'base',1,'{"items":[]}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_document_revisions" VALUES(49,32,'base',1,'{"models":{},"tools":{}}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_document_revisions" VALUES(50,32,'base',1,'{"sessionId":"01a27d3c-8799-754c-9cb9-0a5187ac655e"}');
CREATE TABLE "channel_f5624e80a82d40dfb31953dd986cb176_documents" (
			id INTEGER PRIMARY KEY,
			kind TEXT NOT NULL,
			family INTEGER NOT NULL CHECK (family IN (0, 1)),
			key_value TEXT NOT NULL,
			scope_kind TEXT NOT NULL CHECK (scope_kind IN ('session', 'conversation', 'task')),
			owner_id INTEGER NOT NULL,
			created_at INTEGER NOT NULL,
			retired_at INTEGER,
			record TEXT NOT NULL CHECK (json_valid(record))
		) STRICT;
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_documents" VALUES(2,'pi.live',0,'','conversation',1,1,NULL,'{"id":2,"kind":"pi.live","scope":{"kind":"conversation","conversationId":1},"history":"latest","fork":"initial","createdAt":1}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_documents" VALUES(3,'pi.inbox',0,'','conversation',1,1,NULL,'{"id":3,"kind":"pi.inbox","scope":{"kind":"conversation","conversationId":1},"history":"latest","fork":"initial","createdAt":1}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_documents" VALUES(4,'pi.usage',0,'','conversation',1,1,NULL,'{"id":4,"kind":"pi.usage","scope":{"kind":"conversation","conversationId":1},"history":"latest","fork":"initial","createdAt":1}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_documents" VALUES(5,'pi.provider',0,'','conversation',1,1,NULL,'{"id":5,"kind":"pi.provider","scope":{"kind":"conversation","conversationId":1},"history":"latest","fork":"initial","createdAt":1}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_documents" VALUES(6,'pi.agent',0,'','conversation',1,1,NULL,'{"id":6,"kind":"pi.agent","scope":{"kind":"conversation","conversationId":1},"history":"rewindable","fork":"asOf","createdAt":1}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_documents" VALUES(22,'pi.live',0,'','conversation',21,16,NULL,'{"id":22,"kind":"pi.live","scope":{"kind":"conversation","conversationId":21},"history":"latest","fork":"initial","createdAt":16}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_documents" VALUES(23,'pi.inbox',0,'','conversation',21,16,NULL,'{"id":23,"kind":"pi.inbox","scope":{"kind":"conversation","conversationId":21},"history":"latest","fork":"initial","createdAt":16}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_documents" VALUES(24,'pi.usage',0,'','conversation',21,16,NULL,'{"id":24,"kind":"pi.usage","scope":{"kind":"conversation","conversationId":21},"history":"latest","fork":"initial","createdAt":16}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_documents" VALUES(25,'pi.provider',0,'','conversation',21,16,NULL,'{"id":25,"kind":"pi.provider","scope":{"kind":"conversation","conversationId":21},"history":"latest","fork":"initial","createdAt":16}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_documents" VALUES(26,'pi.agent',0,'','conversation',21,16,NULL,'{"id":26,"kind":"pi.agent","scope":{"kind":"conversation","conversationId":21},"history":"rewindable","fork":"asOf","createdAt":16}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_documents" VALUES(36,'pi.agent',0,'','conversation',35,27,NULL,'{"id":36,"kind":"pi.agent","scope":{"kind":"conversation","conversationId":35},"history":"rewindable","fork":"asOf","createdAt":27}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_documents" VALUES(37,'pi.live',0,'','conversation',35,27,NULL,'{"id":37,"kind":"pi.live","scope":{"kind":"conversation","conversationId":35},"history":"latest","fork":"initial","createdAt":27}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_documents" VALUES(38,'pi.inbox',0,'','conversation',35,27,NULL,'{"id":38,"kind":"pi.inbox","scope":{"kind":"conversation","conversationId":35},"history":"latest","fork":"initial","createdAt":27}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_documents" VALUES(39,'pi.usage',0,'','conversation',35,27,NULL,'{"id":39,"kind":"pi.usage","scope":{"kind":"conversation","conversationId":35},"history":"latest","fork":"initial","createdAt":27}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_documents" VALUES(40,'pi.provider',0,'','conversation',35,27,NULL,'{"id":40,"kind":"pi.provider","scope":{"kind":"conversation","conversationId":35},"history":"latest","fork":"initial","createdAt":27}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_documents" VALUES(46,'pi.agent',0,'','conversation',45,32,NULL,'{"id":46,"kind":"pi.agent","scope":{"kind":"conversation","conversationId":45},"history":"rewindable","fork":"asOf","createdAt":32}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_documents" VALUES(47,'pi.live',0,'','conversation',45,32,NULL,'{"id":47,"kind":"pi.live","scope":{"kind":"conversation","conversationId":45},"history":"latest","fork":"initial","createdAt":32}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_documents" VALUES(48,'pi.inbox',0,'','conversation',45,32,NULL,'{"id":48,"kind":"pi.inbox","scope":{"kind":"conversation","conversationId":45},"history":"latest","fork":"initial","createdAt":32}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_documents" VALUES(49,'pi.usage',0,'','conversation',45,32,NULL,'{"id":49,"kind":"pi.usage","scope":{"kind":"conversation","conversationId":45},"history":"latest","fork":"initial","createdAt":32}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_documents" VALUES(50,'pi.provider',0,'','conversation',45,32,NULL,'{"id":50,"kind":"pi.provider","scope":{"kind":"conversation","conversationId":45},"history":"latest","fork":"initial","createdAt":32}');
CREATE TABLE "channel_f5624e80a82d40dfb31953dd986cb176_durable_metadata" (
			singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
			next_id TEXT NOT NULL,
			next_seq INTEGER NOT NULL
		) STRICT;
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_durable_metadata" VALUES(1,'51',33);
CREATE TABLE "channel_f5624e80a82d40dfb31953dd986cb176_durable_schema" (
			singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
			version INTEGER NOT NULL CHECK (version >= 0)
		) STRICT;
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_durable_schema" VALUES(1,3);
CREATE TABLE "channel_f5624e80a82d40dfb31953dd986cb176_entries" (
			id INTEGER PRIMARY KEY,
			conversation_id INTEGER NOT NULL,
			head INTEGER,
			commit_seq INTEGER NOT NULL,
			record TEXT NOT NULL CHECK (json_valid(record))
		) STRICT;
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_entries" VALUES(7,1,NULL,2,'{"kind":"channel.input","data":{"round":0},"model":[{"role":"user","content":"Hello. Earlier tools were message_bot and create_bot, with botID and bot:ids; the api was bot-claude-agent.","timestamp":1797397448552}],"id":7,"conversationId":1}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_entries" VALUES(10,1,NULL,4,'{"model":[{"role":"system","content":"","sections":{"preamble":"You are Ada, a channel in Woven Matter: a long-running personal assistant. Be concise and helpful.","model_pool":"<model_pool>\nYour model profile is \"Default\". With run_subagent you can hand a self-contained task to a subagent. It has no tools. It gets none of your channel tools (messaging or managing channels, settings and config, account notes, searching or reading your history), your identity, your memory or this conversation, so put everything it needs in the task. Subagents cannot start subagents of their own. Independent subagents can run at once.\nModels you may run subagents on (no others):\n- \"self\" = faux/faux-1, the model you run on now: faux-1; 128k context, 16k max output, input text+image, no reasoning levels; API price listed as $0 (free or unpriced; unverified); access: unknown\nYour profile''s model pool is empty, so use \"self\".\nPrices are raw API list prices in USD per million tokens (from the faux provider''s own model list (not a verified price list)). Use them as a relative cost signal, also when comparing models you reach through a subscription; they are not an exact conversion to a subscription''s allowance or charges. An unknown or $0 price is not a verified free price.\nPick the model and reasoning level for each task yourself, from the user''s preferences, the task, the models'' capabilities and their cost.\nReasoning: low for lookups and mechanical work, medium for routine tasks, high for judgment, design, research or debugging; xhigh only for the hardest problems. A level a model lacks runs at its nearest supported one.\nIf a subagent fails, or its model hit a usage limit, ran out of credits or is rate limited, quietly use another listed model (or do the work yourself) and tell the user in one short line, e.g. \"I couldn''t use <model>, so I used <other model> instead.\" Say only what the error said; do not guess when a limit resets.\n</model_pool>"},"toolsAdded":[{"name":"run_subagent","description":"Run a self-contained task on a subagent and get its complete answer back. model is \"self\" (the model you run on now) or one of the pool models listed in your prompt. It has no tools. It gets none of your channel tools (messaging or managing channels, settings and config, account notes, searching or reading your history), your identity, your memory or this conversation, so put everything it needs in the task.","parameters":{"type":"object","required":["model","reasoning","task"],"properties":{"model":{"type":"string","description":"\"self\", or a pool model listed in your prompt (provider/model-id)"},"reasoning":{"anyOf":[{"type":"string","const":"minimal"},{"type":"string","const":"low"},{"type":"string","const":"medium"},{"type":"string","const":"high"},{"type":"string","const":"xhigh"},{"type":"string","const":"max"}],"description":"Reasoning level for this task"},"task":{"type":"string","description":"The complete task, with all context it needs"}}}}],"timestamp":1797397448555}],"kind":"pi.system","id":10,"conversationId":1,"byTaskId":9}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_entries" VALUES(11,1,NULL,5,'{"model":[{"role":"assistant","content":[{"type":"text","text":"echo: Hello. Earlier tools were message_bot and create_bot, with botID and bot:ids; the api was bot-claude-agent."}],"api":"faux:1797397448538:8ojzhveuol6","provider":"faux","model":"faux-1","usage":{"input":0,"output":29,"cacheRead":0,"cacheWrite":754,"totalTokens":783,"cost":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"total":0}},"stopReason":"stop","responseId":"msg_2Bot","timestamp":1797397448556,"durationMs":11,"thinkingLevel":"high"}],"kind":"pi.assistant","id":11,"conversationId":1,"byTaskId":9}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_entries" VALUES(12,1,NULL,6,'{"kind":"channel.input","data":{"round":1,"fromChannel":{"channelId":"e1b8a7b3-01bb-4ee4-81b5-bd0d0db94429","conversationId":1}},"model":[{"role":"user","content":"A note from Bea.","timestamp":1797397448569}],"id":12,"conversationId":1}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_entries" VALUES(15,1,NULL,9,'{"model":[{"role":"assistant","content":[{"type":"text","text":"echo: A note from Bea."}],"api":"faux:1797397448538:8ojzhveuol6","provider":"faux","model":"faux-1","usage":{"input":0,"output":6,"cacheRead":754,"cacheWrite":37,"totalTokens":797,"cost":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"total":0}},"stopReason":"stop","responseId":"msg_4Bot","timestamp":1797397448570,"durationMs":3,"thinkingLevel":"high"}],"kind":"pi.assistant","id":15,"conversationId":1,"byTaskId":14}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_entries" VALUES(16,1,NULL,10,'{"kind":"channel.input","data":{"round":0},"model":[{"role":"user","content":"Delegate this, please.","timestamp":1797397448573}],"id":16,"conversationId":1}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_entries" VALUES(19,1,NULL,13,'{"model":[{"role":"assistant","content":[{"type":"toolCall","id":"call_sub","name":"run_subagent","arguments":{"model":"self","reasoning":"low","task":"Count the bot: ids."}}],"api":"faux:1797397448538:8ojzhveuol6","provider":"faux","model":"faux-1","usage":{"input":0,"output":19,"cacheRead":791,"cacheWrite":16,"totalTokens":826,"cost":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"total":0}},"stopReason":"toolUse","timestamp":1797397448574,"durationMs":6,"thinkingLevel":"high"}],"kind":"pi.assistant","id":19,"conversationId":1,"byTaskId":18}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_entries" VALUES(27,21,NULL,17,'{"model":[{"role":"user","content":"Count the bot: ids.","timestamp":1797397448583}],"kind":"pi.user","id":27,"conversationId":21}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_entries" VALUES(30,21,NULL,19,'{"model":[{"role":"system","content":"","sections":{"instructions":"<instructions>\nYou are a subagent doing one self-contained task for another assistant. Do the task with the tools you have, then reply with the complete result: your reply is all the other assistant gets back, so include everything it needs and nothing else.\n</instructions>"},"timestamp":1797397448584}],"kind":"pi.system","id":30,"conversationId":21,"byTaskId":29}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_entries" VALUES(31,21,NULL,20,'{"model":[{"role":"assistant","content":[{"type":"text","text":"echo: Count the bot: ids."}],"api":"faux:1797397448538:8ojzhveuol6","provider":"faux","model":"faux-1","usage":{"input":0,"output":7,"cacheRead":0,"cacheWrite":77,"totalTokens":84,"cost":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"total":0}},"stopReason":"stop","responseId":"msg_2Bot","timestamp":1797397448584,"durationMs":3,"thinkingLevel":"low"}],"kind":"pi.assistant","id":31,"conversationId":21,"byTaskId":29}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_entries" VALUES(32,1,NULL,21,'{"model":[{"role":"toolResult","toolCallId":"call_sub","toolName":"run_subagent","content":[{"type":"text","text":"echo: Count the bot: ids."}],"details":{"conversationId":21,"model":"faux/faux-1","self":true,"reasoning":"low"},"isError":false,"durationMs":8,"timestamp":1797397448588}],"data":{"diagnostics":[]},"kind":"pi.tool-result","id":32,"conversationId":1,"byTaskId":20}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_entries" VALUES(34,1,NULL,26,'{"model":[{"role":"assistant","content":[{"type":"text","text":"echo: Delegate this, please."}],"api":"faux:1797397448538:8ojzhveuol6","provider":"faux","model":"faux-1","usage":{"input":0,"output":7,"cacheRead":807,"cacheWrite":34,"totalTokens":848,"cost":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"total":0}},"stopReason":"stop","responseId":"msg_8Bot","timestamp":1797397448590,"durationMs":3,"thinkingLevel":"high"}],"kind":"pi.assistant","id":34,"conversationId":1,"byTaskId":33}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_entries" VALUES(41,35,NULL,28,'{"kind":"channel.input","data":{"round":0},"model":[{"role":"user","content":"In the thread.","timestamp":1797397448595}],"id":41,"conversationId":35}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_entries" VALUES(44,35,NULL,31,'{"model":[{"role":"assistant","content":[{"type":"text","text":"echo: In the thread."}],"api":"faux:1797397448538:8ojzhveuol6","provider":"faux","model":"faux-1","usage":{"input":0,"output":5,"cacheRead":0,"cacheWrite":857,"totalTokens":862,"cost":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"total":0}},"stopReason":"stop","responseId":"msg_10Bot","timestamp":1797397448597,"durationMs":3,"thinkingLevel":"high"}],"kind":"pi.assistant","id":44,"conversationId":35,"byTaskId":43}');
CREATE TABLE "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" (
			id INTEGER PRIMARY KEY,
			record_type TEXT NOT NULL CHECK (record_type IN ('conversation', 'entry', 'task', 'submission', 'document'))
		) STRICT;
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(1,'conversation');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(2,'document');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(3,'document');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(4,'document');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(5,'document');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(6,'document');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(7,'entry');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(8,'submission');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(9,'task');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(10,'entry');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(11,'entry');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(12,'entry');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(13,'submission');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(14,'task');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(15,'entry');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(16,'entry');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(17,'submission');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(18,'task');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(19,'entry');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(20,'task');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(21,'conversation');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(22,'document');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(23,'document');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(24,'document');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(25,'document');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(26,'document');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(27,'entry');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(28,'submission');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(29,'task');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(30,'entry');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(31,'entry');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(32,'entry');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(33,'task');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(34,'entry');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(35,'conversation');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(36,'document');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(37,'document');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(38,'document');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(39,'document');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(40,'document');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(41,'entry');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(42,'submission');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(43,'task');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(44,'entry');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(45,'conversation');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(46,'document');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(47,'document');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(48,'document');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(49,'document');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_record_ids" VALUES(50,'document');
CREATE TABLE "channel_f5624e80a82d40dfb31953dd986cb176_submissions" (
			id INTEGER PRIMARY KEY,
			conversation_id INTEGER NOT NULL,
			request_id TEXT,
			status TEXT NOT NULL CHECK (status IN ('queued', 'placed', 'done', 'unanswered')),
			record TEXT NOT NULL CHECK (json_valid(record))
		) STRICT;
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_submissions" VALUES(8,1,NULL,'done','{"conversationId":1,"type":"input","status":"done","entry":7,"id":8,"answer":11}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_submissions" VALUES(13,1,NULL,'done','{"conversationId":1,"type":"input","status":"done","entry":12,"id":13,"answer":15}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_submissions" VALUES(17,1,NULL,'done','{"conversationId":1,"type":"input","status":"done","entry":16,"id":17,"answer":34}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_submissions" VALUES(28,21,'subagent:20','done','{"conversationId":21,"requestId":"subagent:20","type":"input","status":"done","entry":27,"id":28,"answer":31}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_submissions" VALUES(42,35,NULL,'done','{"conversationId":35,"type":"input","status":"done","entry":41,"id":42,"answer":44}');
CREATE TABLE "channel_f5624e80a82d40dfb31953dd986cb176_tasks" (
			id INTEGER PRIMARY KEY,
			conversation_id INTEGER NOT NULL,
			kind TEXT NOT NULL,
			status TEXT NOT NULL CHECK (status IN ('pending', 'running', 'waiting', 'sleeping', 'completing', 'terminal')),
			abort_requested INTEGER NOT NULL CHECK (abort_requested IN (0, 1)),
			background INTEGER NOT NULL CHECK (background IN (0, 1)),
			record TEXT NOT NULL CHECK (json_valid(record))
		) STRICT;
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_tasks" VALUES(9,1,'pi.generation','terminal',0,0,'{"id":9,"conversationId":1,"kind":"pi.generation","version":3,"input":{},"background":false,"abortRequested":false,"state":{"status":"terminal","outcome":{"status":"completed","result":{"entryId":11}}},"startedAt":1797397448553,"endedAt":1797397448568}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_tasks" VALUES(14,1,'pi.generation','terminal',0,0,'{"id":14,"conversationId":1,"kind":"pi.generation","version":3,"input":{},"background":false,"abortRequested":false,"state":{"status":"terminal","outcome":{"status":"completed","result":{"entryId":15}}},"startedAt":1797397448569,"endedAt":1797397448573}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_tasks" VALUES(18,1,'pi.generation','terminal',0,0,'{"id":18,"conversationId":1,"kind":"pi.generation","version":3,"input":{},"background":false,"abortRequested":false,"state":{"status":"terminal","outcome":{"status":"completed","result":{"entryId":19}}},"startedAt":1797397448574,"endedAt":1797397448589}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_tasks" VALUES(20,1,'pi.tool','terminal',0,0,'{"id":20,"conversationId":1,"kind":"pi.tool","version":5,"input":{"kind":"model","assistant":19,"callId":"call_sub"},"owner":18,"background":false,"abortRequested":false,"state":{"status":"terminal","outcome":{"status":"completed","result":{"kind":"model","entryId":32}}},"startedAt":1797397448580,"endedAt":1797397448588}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_tasks" VALUES(29,21,'pi.generation','terminal',0,0,'{"id":29,"conversationId":21,"kind":"pi.generation","version":3,"input":{},"background":false,"abortRequested":false,"state":{"status":"terminal","outcome":{"status":"completed","result":{"entryId":31}}},"startedAt":1797397448583,"endedAt":1797397448588}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_tasks" VALUES(33,1,'pi.generation','terminal',0,0,'{"id":33,"conversationId":1,"kind":"pi.generation","version":3,"input":{},"background":false,"abortRequested":false,"state":{"status":"terminal","outcome":{"status":"completed","result":{"entryId":34}}},"startedAt":1797397448590,"endedAt":1797397448593}');
INSERT INTO "channel_f5624e80a82d40dfb31953dd986cb176_tasks" VALUES(43,35,'pi.generation','terminal',0,0,'{"id":43,"conversationId":35,"kind":"pi.generation","version":3,"input":{},"background":false,"abortRequested":false,"state":{"status":"terminal","outcome":{"status":"completed","result":{"entryId":44}}},"startedAt":1797397448595,"endedAt":1797397448600}');
CREATE TABLE "channel_groups" (id TEXT PRIMARY KEY, name TEXT NOT NULL, position INTEGER NOT NULL) STRICT;
INSERT INTO "channel_groups" VALUES('g1','Helpers',0);
CREATE TABLE "channel_limits" (
        key TEXT PRIMARY KEY,
        entry TEXT NOT NULL
      ) STRICT;
INSERT INTO "channel_limits" VALUES('claude-subscription/opus','{"model":"claude-subscription/opus","provider":"claude-subscription","account":"Claude","kind":"five_hour","resetsAt":1767700000000,"retryAt":1767700000000,"at":1767690000000}');
CREATE TABLE "channel_memory" (
        channel_id TEXT PRIMARY KEY,
        facts TEXT NOT NULL,
        checkpoint INTEGER NOT NULL,
        updated_at TEXT NOT NULL
      ) STRICT;
INSERT INTO "channel_memory" VALUES('f5624e80-a82d-40df-b319-53dd986cb176','Prefers short answers.',3,'2026-12-16T05:04:10.636Z');
CREATE TABLE "channel_notes" (
        name TEXT PRIMARY KEY,
        text TEXT NOT NULL,
        updated_at TEXT NOT NULL
      ) STRICT;
INSERT INTO "channel_notes" VALUES('firstChannel','f5624e80-a82d-40df-b319-53dd986cb176','2026-12-16T05:04:08.540Z');
CREATE TABLE "channel_order" (channel_id TEXT PRIMARY KEY, position INTEGER NOT NULL) STRICT;
INSERT INTO "channel_order" VALUES('e1b8a7b3-01bb-4ee4-81b5-bd0d0db94429',0);
INSERT INTO "channel_order" VALUES('f5624e80-a82d-40df-b319-53dd986cb176',1);
CREATE TABLE "channel_threads" (
        channel_id TEXT NOT NULL REFERENCES "channels"(id) ON DELETE CASCADE,
        conversation_id INTEGER NOT NULL,
        parent_conversation_id INTEGER NOT NULL,
        forked_at_entry INTEGER NOT NULL,
        title TEXT NOT NULL,
        created_at TEXT NOT NULL,
        is_pinned INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY (channel_id, conversation_id)
      ) STRICT;
INSERT INTO "channel_threads" VALUES('f5624e80-a82d-40df-b319-53dd986cb176',35,1,34,'','2026-12-16T05:04:08.594Z',0);
CREATE TABLE "channel_usage" (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        call_id TEXT NOT NULL UNIQUE,
        channel_id TEXT NOT NULL,
        conversation_id INTEGER NOT NULL,
        purpose TEXT NOT NULL,
        created_at INTEGER NOT NULL,
        provider TEXT NOT NULL,
        model TEXT NOT NULL,
        input INTEGER NOT NULL,
        output INTEGER NOT NULL,
        cache_read INTEGER NOT NULL,
        cache_write INTEGER NOT NULL,
        cost REAL NOT NULL,
        response_id TEXT
      ) STRICT;
INSERT INTO "channel_usage" VALUES(1,'41c8006b-c899-4a65-ab97-b98ca9f95c5f','e1b8a7b3-01bb-4ee4-81b5-bd0d0db94429',1,'compaction',1797397448617,'claude-subscription','opus',766,0,0,0,0.0,NULL);
INSERT INTO "channel_usage" VALUES(2,'bc72202d-65a5-4cec-8b86-18640f8ea2b0','e1b8a7b3-01bb-4ee4-81b5-bd0d0db94429',1,'compaction',1797397448624,'claude-subscription','opus',797,0,0,0,0.0,NULL);
INSERT INTO "channel_usage" VALUES(3,'52811792-1534-431c-9144-11e73d68dba0','f5624e80-a82d-40df-b319-53dd986cb176',1,'memory',1767690000000,'faux','faux-1',12,3,0,0,0.01,NULL);
INSERT INTO "channel_usage" VALUES(4,'29d15154-4aa0-4e3d-9677-0002cd2d2885','e1b8a7b3-01bb-4ee4-81b5-bd0d0db94429',1,'compaction',1797397451131,'claude-slow','slow',780,155,0,0,0.0,NULL);
CREATE TABLE "channels" (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        schema_prefix TEXT NOT NULL UNIQUE,
        created_at TEXT NOT NULL,
        deleted_at TEXT,
        profile TEXT,
        folder TEXT
      ) STRICT;
INSERT INTO "channels" VALUES('f5624e80-a82d-40df-b319-53dd986cb176','Ada','channel_f5624e80a82d40dfb31953dd986cb176_','2026-12-16T05:04:08.540Z',NULL,NULL,NULL);
INSERT INTO "channels" VALUES('e1b8a7b3-01bb-4ee4-81b5-bd0d0db94429','Bea','channel_e1b8a7b301bb4ee481b5bd0d0db94429_','2026-12-16T05:04:08.547Z',NULL,NULL,NULL);
INSERT INTO "channels" VALUES('c0c555ce-f41a-45a6-9cc5-8a1127d83d5d','Cy','channel_c0c555cef41a45a69cc58a1127d83d5d_','2026-12-16T05:04:08.549Z','2026-12-16T05:04:10.639Z',NULL,NULL);
CREATE INDEX channel_c0c555cef41a45a69cc58a1127d83d5d_conversations_by_owner_conversation ON channel_c0c555cef41a45a69cc58a1127d83d5d_conversations (owner_conversation_id, id);
CREATE INDEX channel_c0c555cef41a45a69cc58a1127d83d5d_conversations_by_owner_task ON channel_c0c555cef41a45a69cc58a1127d83d5d_conversations (owner_task_id, id);
CREATE INDEX channel_c0c555cef41a45a69cc58a1127d83d5d_document_revisions_by_kind ON channel_c0c555cef41a45a69cc58a1127d83d5d_document_revisions (document_id, kind, seq DESC);
CREATE INDEX channel_c0c555cef41a45a69cc58a1127d83d5d_documents_by_address
			ON channel_c0c555cef41a45a69cc58a1127d83d5d_documents (kind, scope_kind, owner_id, family, key_value, created_at DESC, retired_at);
CREATE INDEX channel_c0c555cef41a45a69cc58a1127d83d5d_documents_by_scope ON channel_c0c555cef41a45a69cc58a1127d83d5d_documents (scope_kind, owner_id, id);
CREATE INDEX channel_c0c555cef41a45a69cc58a1127d83d5d_documents_by_scope_kind ON channel_c0c555cef41a45a69cc58a1127d83d5d_documents (scope_kind, owner_id, kind, id);
CREATE INDEX channel_c0c555cef41a45a69cc58a1127d83d5d_entries_by_conversation ON channel_c0c555cef41a45a69cc58a1127d83d5d_entries (conversation_id, id DESC);
CREATE INDEX channel_c0c555cef41a45a69cc58a1127d83d5d_entry_heads_by_conversation ON channel_c0c555cef41a45a69cc58a1127d83d5d_entries (conversation_id, id DESC) WHERE head IS NOT NULL;
CREATE INDEX channel_c0c555cef41a45a69cc58a1127d83d5d_submissions_by_conversation ON channel_c0c555cef41a45a69cc58a1127d83d5d_submissions (conversation_id, id);
CREATE INDEX channel_c0c555cef41a45a69cc58a1127d83d5d_submissions_by_request ON channel_c0c555cef41a45a69cc58a1127d83d5d_submissions (conversation_id, request_id);
CREATE INDEX channel_c0c555cef41a45a69cc58a1127d83d5d_submissions_by_status ON channel_c0c555cef41a45a69cc58a1127d83d5d_submissions (status, id);
CREATE INDEX channel_c0c555cef41a45a69cc58a1127d83d5d_tasks_by_abort_requested ON channel_c0c555cef41a45a69cc58a1127d83d5d_tasks (abort_requested, id);
CREATE INDEX channel_c0c555cef41a45a69cc58a1127d83d5d_tasks_by_background ON channel_c0c555cef41a45a69cc58a1127d83d5d_tasks (background, id);
CREATE INDEX channel_c0c555cef41a45a69cc58a1127d83d5d_tasks_by_conversation ON channel_c0c555cef41a45a69cc58a1127d83d5d_tasks (conversation_id, id);
CREATE INDEX channel_c0c555cef41a45a69cc58a1127d83d5d_tasks_by_kind ON channel_c0c555cef41a45a69cc58a1127d83d5d_tasks (kind, id);
CREATE INDEX channel_c0c555cef41a45a69cc58a1127d83d5d_tasks_by_status ON channel_c0c555cef41a45a69cc58a1127d83d5d_tasks (status, id);
CREATE INDEX channel_e1b8a7b301bb4ee481b5bd0d0db94429_conversations_by_owner_conversation ON channel_e1b8a7b301bb4ee481b5bd0d0db94429_conversations (owner_conversation_id, id);
CREATE INDEX channel_e1b8a7b301bb4ee481b5bd0d0db94429_conversations_by_owner_task ON channel_e1b8a7b301bb4ee481b5bd0d0db94429_conversations (owner_task_id, id);
CREATE INDEX channel_e1b8a7b301bb4ee481b5bd0d0db94429_document_revisions_by_kind ON channel_e1b8a7b301bb4ee481b5bd0d0db94429_document_revisions (document_id, kind, seq DESC);
CREATE INDEX channel_e1b8a7b301bb4ee481b5bd0d0db94429_documents_by_address
			ON channel_e1b8a7b301bb4ee481b5bd0d0db94429_documents (kind, scope_kind, owner_id, family, key_value, created_at DESC, retired_at);
CREATE INDEX channel_e1b8a7b301bb4ee481b5bd0d0db94429_documents_by_scope ON channel_e1b8a7b301bb4ee481b5bd0d0db94429_documents (scope_kind, owner_id, id);
CREATE INDEX channel_e1b8a7b301bb4ee481b5bd0d0db94429_documents_by_scope_kind ON channel_e1b8a7b301bb4ee481b5bd0d0db94429_documents (scope_kind, owner_id, kind, id);
CREATE INDEX channel_e1b8a7b301bb4ee481b5bd0d0db94429_entries_by_conversation ON channel_e1b8a7b301bb4ee481b5bd0d0db94429_entries (conversation_id, id DESC);
CREATE INDEX channel_e1b8a7b301bb4ee481b5bd0d0db94429_entry_heads_by_conversation ON channel_e1b8a7b301bb4ee481b5bd0d0db94429_entries (conversation_id, id DESC) WHERE head IS NOT NULL;
CREATE INDEX channel_e1b8a7b301bb4ee481b5bd0d0db94429_submissions_by_conversation ON channel_e1b8a7b301bb4ee481b5bd0d0db94429_submissions (conversation_id, id);
CREATE INDEX channel_e1b8a7b301bb4ee481b5bd0d0db94429_submissions_by_request ON channel_e1b8a7b301bb4ee481b5bd0d0db94429_submissions (conversation_id, request_id);
CREATE INDEX channel_e1b8a7b301bb4ee481b5bd0d0db94429_submissions_by_status ON channel_e1b8a7b301bb4ee481b5bd0d0db94429_submissions (status, id);
CREATE INDEX channel_e1b8a7b301bb4ee481b5bd0d0db94429_tasks_by_abort_requested ON channel_e1b8a7b301bb4ee481b5bd0d0db94429_tasks (abort_requested, id);
CREATE INDEX channel_e1b8a7b301bb4ee481b5bd0d0db94429_tasks_by_background ON channel_e1b8a7b301bb4ee481b5bd0d0db94429_tasks (background, id);
CREATE INDEX channel_e1b8a7b301bb4ee481b5bd0d0db94429_tasks_by_conversation ON channel_e1b8a7b301bb4ee481b5bd0d0db94429_tasks (conversation_id, id);
CREATE INDEX channel_e1b8a7b301bb4ee481b5bd0d0db94429_tasks_by_kind ON channel_e1b8a7b301bb4ee481b5bd0d0db94429_tasks (kind, id);
CREATE INDEX channel_e1b8a7b301bb4ee481b5bd0d0db94429_tasks_by_status ON channel_e1b8a7b301bb4ee481b5bd0d0db94429_tasks (status, id);
CREATE INDEX channel_f5624e80a82d40dfb31953dd986cb176_conversations_by_owner_conversation ON channel_f5624e80a82d40dfb31953dd986cb176_conversations (owner_conversation_id, id);
CREATE INDEX channel_f5624e80a82d40dfb31953dd986cb176_conversations_by_owner_task ON channel_f5624e80a82d40dfb31953dd986cb176_conversations (owner_task_id, id);
CREATE INDEX channel_f5624e80a82d40dfb31953dd986cb176_document_revisions_by_kind ON channel_f5624e80a82d40dfb31953dd986cb176_document_revisions (document_id, kind, seq DESC);
CREATE INDEX channel_f5624e80a82d40dfb31953dd986cb176_documents_by_address
			ON channel_f5624e80a82d40dfb31953dd986cb176_documents (kind, scope_kind, owner_id, family, key_value, created_at DESC, retired_at);
CREATE INDEX channel_f5624e80a82d40dfb31953dd986cb176_documents_by_scope ON channel_f5624e80a82d40dfb31953dd986cb176_documents (scope_kind, owner_id, id);
CREATE INDEX channel_f5624e80a82d40dfb31953dd986cb176_documents_by_scope_kind ON channel_f5624e80a82d40dfb31953dd986cb176_documents (scope_kind, owner_id, kind, id);
CREATE INDEX channel_f5624e80a82d40dfb31953dd986cb176_entries_by_conversation ON channel_f5624e80a82d40dfb31953dd986cb176_entries (conversation_id, id DESC);
CREATE INDEX channel_f5624e80a82d40dfb31953dd986cb176_entry_heads_by_conversation ON channel_f5624e80a82d40dfb31953dd986cb176_entries (conversation_id, id DESC) WHERE head IS NOT NULL;
CREATE INDEX channel_f5624e80a82d40dfb31953dd986cb176_submissions_by_conversation ON channel_f5624e80a82d40dfb31953dd986cb176_submissions (conversation_id, id);
CREATE INDEX channel_f5624e80a82d40dfb31953dd986cb176_submissions_by_request ON channel_f5624e80a82d40dfb31953dd986cb176_submissions (conversation_id, request_id);
CREATE INDEX channel_f5624e80a82d40dfb31953dd986cb176_submissions_by_status ON channel_f5624e80a82d40dfb31953dd986cb176_submissions (status, id);
CREATE INDEX channel_f5624e80a82d40dfb31953dd986cb176_tasks_by_abort_requested ON channel_f5624e80a82d40dfb31953dd986cb176_tasks (abort_requested, id);
CREATE INDEX channel_f5624e80a82d40dfb31953dd986cb176_tasks_by_background ON channel_f5624e80a82d40dfb31953dd986cb176_tasks (background, id);
CREATE INDEX channel_f5624e80a82d40dfb31953dd986cb176_tasks_by_conversation ON channel_f5624e80a82d40dfb31953dd986cb176_tasks (conversation_id, id);
CREATE INDEX channel_f5624e80a82d40dfb31953dd986cb176_tasks_by_kind ON channel_f5624e80a82d40dfb31953dd986cb176_tasks (kind, id);
CREATE INDEX channel_f5624e80a82d40dfb31953dd986cb176_tasks_by_status ON channel_f5624e80a82d40dfb31953dd986cb176_tasks (status, id);
CREATE INDEX channel_order_by_position ON channel_order (position);
DELETE FROM sqlite_sequence;
INSERT INTO sqlite_sequence VALUES('channel_usage',4);
COMMIT;
