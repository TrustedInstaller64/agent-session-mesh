import Foundation

public enum MCPToolSchemas {
    private static let findingItemProperties: [String: [String: Any]] = [
        "id": ["type": "string", "description": "问题编号（如 F1）"],
        "severity": ["type": "string", "enum": ["critical", "major", "minor"]],
        "category": ["type": "string", "description": "问题维度分类"],
        "title": ["type": "string", "description": "问题标题"],
        "file": ["type": "string", "description": "相对文件路径"],
        "line": ["type": "string", "description": "行号或行区间"],
        "why": ["type": "string", "description": "缺陷原因分析"],
        "fix": ["type": "string", "description": "建议修复方案"],
        "confidence": ["type": "string", "enum": ["high", "medium"], "description": "证据置信度（默认 high）"]
    ]

    private static let findingsFieldSchema: [String: Any] = [
        "type": "array",
        "description": "本次派发给该 Fork 的结构化代码审查问题列表（可传入全量问题交由单 Fork 处理，或按不同子任务切片分批派给多个 Fork；非代码审查任务可省略）",
        "items": [
            "type": "object",
            "properties": findingItemProperties
        ] as [String: Any]
    ]

    private static let acceptanceFieldSchema: [String: Any] = [
        "type": "array",
        "description": "通用开发/重构任务的验收标准列表",
        "items": ["type": "string"] as [String: Any]
    ]

    public static let definitions: [[String: Any]] = [
        [
            "name": "mesh_list_peers",
            "description": "列出当前项目内活跃的同仓库会话（Peer）与 Fork 分支任务状态（含集群模式、模型与思考深度及 PR 进度）。",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "workspacePath": ["type": "string", "description": "工作区路径（留空则使用当前工作目录）"],
                    "includeCompletedForks": ["type": "boolean", "description": "是否包含已结案的 Fork 任务（默认 true）"]
                ]
            ]
        ],
        [
            "name": "mesh_read_peer",
            "description": "只读获取指定同项目 Peer 会话最新摘要，或指定 Fork 任务（jobId）的模型与思考深度、执行总结、复审/验收结论、Diff 统计与最近双向管道消息。",
            "inputSchema": [
                "type": "object",
                "required": ["targetId"],
                "properties": [
                    "targetId": ["type": "string", "description": "目标会话 ID 或 Fork 任务 jobId（如 mf-xxxx）"],
                    "maxChars": ["type": "integer", "description": "返回摘要最大字符数（默认 2400）"]
                ]
            ]
        ],
        [
            "name": "mesh_fork_fix",
            "description": "创建无损脏树快照与隔离 Git Worktree，派生显式 Fork 会话执行审查修复或通用开发/重构（支持 single/team/swarm/swarm-team/ultracode 五模集群与验收去重；主会话可按子任务耦合度与文件重叠情况中立自主选择派生单个 Fork，或对不同子任务并行调用多次派生多个独立 Fork）。验收/异常结案后均通过双擎实时管道自动唤醒主分支；顶层主会话将所需的全部 Fork 派发完毕（默认 wait:false）后请直接结束回合等待唤醒（严禁设 schedule timer 轮询），在 run_workflow 脚本内需同步拿结果请传 wait:true。",
            "inputSchema": [
                "type": "object",
                "required": ["workspacePath", "model", "thinkingLevel"],
                "properties": [
                    "workspacePath": ["type": "string", "description": "目标 Git 仓库工作区路径"],
                    "parentConversationId": ["type": "string", "description": "主会话 Conversation ID（强烈建议传入自身会话 ID 以确保模型继承与完成唤醒精确命中主会话；省略时将自动从活跃名册推断）"],
                    "title": ["type": "string", "description": "任务标题"],
                    "goal": ["type": "string", "description": "任务目标描述"],
                    "note": ["type": "string", "description": "补充要求或约束"],
                    "taskKind": ["type": "string", "enum": ["review_fix", "general_fix", "feature", "refactor"], "description": "任务类型"],
                    "clusterMode": ["type": "string", "enum": ["single", "team", "swarm", "swarm-team", "ultracode"], "description": "执行模式（默认 single；ultracode 与 swarm-team 自动复用内置 claude-verifier 强验收）"],
                    "acceptanceCriteria": acceptanceFieldSchema,
                    "skipExternalReview": ["type": "boolean", "description": "是否跳过外部 code-reviewer（未传时按 clusterMode 自动推导）"],
                    "findings": findingsFieldSchema,
                    "model": ["type": "string", "description": "必填模型规格：传 \"inherit\" 从父会话 transcript.jsonl 真实继承单模/双模编排器模型（无轨迹时安全保底 gemini-4-carbon-high，杜绝省略 model 回退默认 flash/Hydrogen），或传官方模型 ID、家族名称（如 Gemini Carbon、Claude Opus 5.5）或 orchestrator:<planner>[+<executor>]"],
                    "thinkingLevel": ["type": "string", "enum": ["low", "medium", "high", "xhigh", "inherit"], "description": "必填思考深度：low / medium / high / xhigh / inherit（Carbon 与 Claude 传 xhigh 自动收敛至 high；传 inherit 自动继承模型内嵌档位或父会话真实思考深度）"],
                    "modelLabel": ["type": "string", "description": "可选自定义模型显示名称"],
                    "projectId": ["type": "string", "description": "可选桌面端项目 ID"],
                    "language": ["type": "string", "description": "语言 zh 或 en（默认 zh）"],
                    "maxRounds": ["type": "integer", "description": "修复与验收最大轮数（1~3，默认 2）"],
                    "autoMerge": ["type": "boolean", "description": "Fork 完成后是否自动合入主分支（默认 false，推荐交由主分支审阅后调用 mesh_merge_fork）"],
                    "autoCreatePR": ["type": "boolean", "description": "验收通过后是否自动创建远端 PR 或本地 PR 分支并唤醒主分支（默认 true）"],
                    "wait": ["type": "boolean", "description": "是否同步阻塞等待执行完毕（默认 false：顶层主会话将所需的单个或多个 Fork 派发完毕后请直接结束回合等待自动唤醒，严禁设 timer 轮询；在 run_workflow 脚本内需同步结果时请传 true）"]
                ]
            ]
        ],
        [
            "name": "mesh_send_peer",
            "description": "双向实时直达通信管道（穿透运行中保留队列）：主分支可随时向运行中或空闲的 Fork 发送 directive/answer/sync；Fork 会话可向绑定的主分支（targetId: \"parent\"）实时发送 question/sync 并支持 waitReplySeconds 同步等待主分支答复。",
            "inputSchema": [
                "type": "object",
                "required": ["message"],
                "properties": [
                    "targetId": ["type": "string", "description": "目标标识：主分支传 jobId（如 mf-xxxx）；Fork 会话传 \"parent\""],
                    "jobId": ["type": "string", "description": "Fork 任务 ID（如 mf-xxxx）：主分支可作为 targetId 别名；桌面端显式 Fork 会话向 targetId=\"parent\" 发送时一并传入以在共享 MCP 进程中精确定位所属任务"],
                    "message": ["type": "string", "description": "发送的正文内容"],
                    "kind": ["type": "string", "enum": ["directive", "question", "answer", "sync"], "description": "消息类别（主→Fork 默认 directive，Fork→主 默认 question）"],
                    "replyTo": ["type": "string", "description": "可选，回复对应的消息 ID（mp-xxxx）"],
                    "delivery": ["type": "string", "enum": ["direct", "when_idle"], "description": "投递策略（默认 direct：运行中步间即时送达，空闲毫秒级唤醒）"],
                    "waitReplySeconds": ["type": "integer", "description": "可选，同步等待对端 answer 回复的最长秒数（默认 0 异步立即返回，最大 300）"],
                    "runReview": ["type": "boolean", "description": "对空闲 CLI Fork 追加修复后是否重跑验收（默认 true）"]
                ]
            ]
        ],
        [
            "name": "mesh_merge_fork",
            "description": "将已验收通过并经主分支审阅确认的 Fork PR 分支无损合入主分支/主工作区（或推送创建远端 PR），自动回收临时 Worktree；主会话收到 Fork 回复决定合入并归档时，推荐一并传入 archiveConversation: true 一步完成合入与分支对话归档。",
            "inputSchema": [
                "type": "object",
                "required": ["jobId"],
                "properties": [
                    "jobId": ["type": "string", "description": "目标 Fork 任务 jobId"],
                    "strategy": ["type": "string", "enum": ["auto", "merge", "pr", "patch"], "description": "合入策略"],
                    "prTitle": ["type": "string", "description": "创建 PR 时的标题（可选）"],
                    "prBody": ["type": "string", "description": "创建 PR 时的正文（可选）"],
                    "baseBranch": ["type": "string", "description": "PR 目标基分支（可选）"],
                    "keepWorktree": ["type": "boolean", "description": "完成后是否保留 Worktree 目录（默认 false）"],
                    "force": ["type": "boolean", "description": "是否在未达 ready_to_merge 时强制合入（默认 false）"],
                    "archiveConversation": ["type": "boolean", "description": "合入完成后是否同时归档对应的 Fork 分支对话（默认 false；任务已闭环无需保留对话时推荐传 true 一步合入归档）"]
                ]
            ]
        ],
        [
            "name": "mesh_archive_fork",
            "description": "主会话收到 Fork 回复并评估无需继续保留该 Fork 时，将其分支对话（及派生子会话）归档以保持左侧列表整洁；支持单任务归档（桌面端交互已完结的非终态任务可传 force: true，若后台仍有存活编排进程则自动拦截保护）或按工作区批量归档已结案分支。",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "jobId": ["type": "string", "description": "目标 Fork 任务 jobId 或 forkConversationId（与 allCompleted 二选一）"],
                    "allCompleted": ["type": "boolean", "description": "是否批量归档所有已结案（merged/pr_created/failed/canceled）的 Fork 分支对话（默认 false）"],
                    "workspacePath": ["type": "string", "description": "批量归档时限定的工作区路径（可选）"],
                    "parentConversationId": ["type": "string", "description": "批量归档时限定的父会话 ID（可选）"],
                    "force": ["type": "boolean", "description": "单任务归档时是否允许强制归档非终态（如 ready_to_merge / needs_attention，或无存活外部编排进程的桌面端已完结分支）对话（默认 false；后台存在存活 workerPid/childPid 时仍会拒绝）"]
                ]
            ]
        ]
    ]
}
