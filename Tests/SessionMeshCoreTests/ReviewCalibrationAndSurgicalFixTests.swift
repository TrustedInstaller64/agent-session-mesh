import Foundation
import Testing
@testable import SessionMeshCore

struct ReviewCalibrationAndSurgicalFixTests {
    @Test func reviewFindingConfidenceDefaultsAndLegacyJSONBackwardCompatibility() throws {
        let defaultItem = ReviewFindingItem(id: "F1", title: "默认高置信")
        #expect(defaultItem.confidence == "high")

        let blankConfItem = ReviewFindingItem(id: "F2", title: "空白回退", confidence: "   ")
        #expect(blankConfItem.confidence == "high")

        let mediumItem = ReviewFindingItem(id: "F3", severity: "major", title: "中等置信", confidence: "medium")
        #expect(mediumItem.confidence == "medium")

        // 模拟旧版 fork-jobs.json 持久化条目（缺失 confidence 键）
        let legacyFindingJSON = """
        {
            "id": "OLD-1",
            "severity": "critical",
            "category": "security",
            "title": "旧版持久化缺陷",
            "file": "Sources/Core.swift",
            "line": "42",
            "why": "历史原因",
            "fix": "最小修复"
        }
        """
        let decodedLegacy = try JSONDecoder().decode(ReviewFindingItem.self, from: Data(legacyFindingJSON.utf8))
        #expect(decodedLegacy.id == "OLD-1")
        #expect(decodedLegacy.severity == "critical")
        #expect(decodedLegacy.confidence == "high")

        // 验证未知非空 confidence 解码保留且 Codable 往返一致
        let customItem = ReviewFindingItem(id: "F4", severity: "major", title: "推测项", confidence: "speculative")
        let encoded = try JSONEncoder().encode(customItem)
        let roundTripped = try JSONDecoder().decode(ReviewFindingItem.self, from: encoded)
        #expect(roundTripped == customItem)
        #expect(roundTripped.confidence == "speculative")

        // 验证旧版 ForkReviewRound JSON（blockingItems 内缺 confidence 字段）可无损反序列化
        let legacyRoundJSON = """
        {
            "round": 1,
            "verdict": "REQUEST_CHANGES",
            "blockingCount": 1,
            "totalFindings": 1,
            "summary": "旧轮次记录",
            "blockingItems": [\(legacyFindingJSON)]
        }
        """
        let decodedRound = try JSONDecoder().decode(ForkReviewRound.self, from: Data(legacyRoundJSON.utf8))
        #expect(decodedRound.blockingItems.first?.confidence == "high")
    }

    @Test func extractReviewReportDowngradesNonBlockingRequestChangesAndPreservesTrueBlockers() {
        // 1. REQUEST_CHANGES + 仅 minor（即使 confidence 为 high 或缺省） -> 自动降级为 COMMENT 并放行
        let minorOnlyRaw = """
        {
            "verdict": "REQUEST_CHANGES",
            "summary": "挑了一点命名微瑕",
            "findings": [
                {"id": "R1", "severity": "minor", "confidence": "high", "title": "变量命名偏好", "file": "a.swift", "line": 10}
            ]
        }
        """
        let minorReport = AgyStreamParser.extractReviewReport(from: minorOnlyRaw)
        #expect(minorReport?.verdict == "COMMENT")
        #expect(minorReport?.blockingFindings.isEmpty == true)
        #expect(minorReport?.isApproved == true)

        // 2. REQUEST_CHANGES + major/critical 但 confidence 为 medium 或其他非空值（如 low/uncertain -> 规范化为 medium） -> 自动降级为 COMMENT
        let mediumAndSpeculativeRaw = """
        ```json
        {
            "verdict": "REQUEST_CHANGES",
            "summary": "基于假设的过度审查",
            "findings": [
                {"id": "R1", "severity": "major", "confidence": "medium", "title": "未实现额外扩展"},
                {"id": "R2", "severity": "critical", "confidence": "low", "title": "极端病态输入假设"}
            ]
        }
        ```
        """
        let downgraded = AgyStreamParser.extractReviewReport(from: mediumAndSpeculativeRaw)
        #expect(downgraded?.verdict == "COMMENT")
        #expect(downgraded?.findings.count == 2)
        #expect(downgraded?.findings[0].confidence == "medium")
        #expect(downgraded?.findings[1].confidence == "medium")
        #expect(downgraded?.blockingFindings.isEmpty == true)
        #expect(downgraded?.isApproved == true)

        // 3. REQUEST_CHANGES + 含至少 1 条 high（含缺省默认 high 或大写 HIGH）的 major/critical -> 保持 REQUEST_CHANGES 严格阻断
        let mixedWithHighMajorRaw = """
        {
            "verdict": "REQUEST_CHANGES",
            "summary": "存在实证回归",
            "findings": [
                {"id": "R1", "severity": "major", "confidence": "medium", "title": "非阻断建议"},
                {"id": "R2", "severity": "major", "confidence": "HIGH", "title": "实证空指针崩溃"},
                {"id": "R3", "severity": "critical", "title": "缺省置信度默认按 high 阻断"}
            ]
        }
        """
        let blockingReport = AgyStreamParser.extractReviewReport(from: mixedWithHighMajorRaw)
        #expect(blockingReport?.verdict == "REQUEST_CHANGES")
        #expect(blockingReport?.blockingFindings.map(\.id) == ["R2", "R3"])
        #expect(blockingReport?.isApproved == false)

        // 4. REQUEST_CHANGES + findings 为空 -> 保持 REQUEST_CHANGES 不误放行
        let emptyFindingsRC = AgyStreamParser.extractReviewReport(
            from: #"{"verdict":"REQUEST_CHANGES","summary":"原始目标完全未实现","findings":[]}"#
        )
        #expect(emptyFindingsRC?.verdict == "REQUEST_CHANGES")
        #expect(emptyFindingsRC?.isApproved == false)

        // 5. 直接调用 ParsedReviewReport 构造器 -> 严格保留传入 verdict 不篡改
        let directConstructed = ParsedReviewReport(
            verdict: "REQUEST_CHANGES",
            summary: "直接构造",
            findings: [ReviewFindingItem(id: "M1", severity: "major", title: "中等", confidence: "medium")]
        )
        #expect(directConstructed.verdict == "REQUEST_CHANGES")
        #expect(directConstructed.blockingFindings.isEmpty)
        #expect(!directConstructed.isApproved)
    }

    @Test func runnerApprovesInSingleRoundWhenReviewerOverReviewsWithMediumConfidence() throws {
        let root = try TestSandbox.makeTempDir(prefix: "over-review-gate")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try TestSandbox.makeGitRepo(in: root)
        let mockAgy = root.appendingPathComponent("mock-agy-overreview.py")

        try TestSandbox.writeExecutableScript("""
        #!/usr/bin/env python3
        import json, sys
        from pathlib import Path
        args = sys.argv[1:]
        if "--agent" in args and "code-reviewer" in args:
            rep = {
                "verdict": "REQUEST_CHANGES",
                "summary": "挑刺能力边界与主动超时阈值",
                "findings": [{
                    "id": "R1",
                    "severity": "major",
                    "confidence": "medium",
                    "category": "reliability",
                    "title": "60s 保护阈值可能截断超长任务",
                    "file": "app.txt",
                    "line": "2",
                    "why": "假设外部任务运行 10 小时",
                    "fix": "重构整个调度层"
                }]
            }
            print(json.dumps({"event": "result", "result": {"response": json.dumps(rep, ensure_ascii=False)}}))
        else:
            (Path.cwd() / "app.txt").write_text("line1\\nbuggy_value = 77\\nline3\\n", encoding="utf-8")
            print(json.dumps({"event": "result", "result": {"conversation_id": "fc-cal-1", "response": "已完成最小切口修复"}}))
        """, to: mockAgy)

        let runner = ForkFixRunner(
            store: ForkJobStore(fileURL: root.appendingPathComponent("jobs.json")),
            worktreesRoot: root.appendingPathComponent("wts"),
            agyExecutable: mockAgy.path,
            endpointProvider: { nil }
        )
        let created = try runner.createJob(from: ForkFixRequest(
            workspacePath: repo.path,
            goal: "更新 buggy_value 为 77",
            maxRounds: 2,
            autoMerge: false
        ))
        let finished = try #require(runner.executeJob(jobId: created.jobId))
        #expect(finished.state == .readyToMerge)
        #expect(finished.currentRound == 1)
        #expect(finished.verdict == "COMMENT")
        #expect(finished.rounds.first?.blockingCount == 0)
        #expect(finished.rounds.first?.totalFindings == 1)
    }

    @Test func reReviewAndFixPromptsEnforceAntiOverReviewExemptionsAndSurgicalFixDiscipline() {
        var job = ForkJobRecord(
            jobId: "mf-prompt01",
            parentConversationId: "cid-main",
            projectRoot: "/tmp/repo",
            workspacePath: "/tmp/repo",
            title: "升级审查校准",
            goal: "消除过度审查"
        )
        job.worktreePath = "/tmp/wt/mf-prompt01"
        job.baselineCommit = "abc1234"

        let reReviewPrompt = SpawnTemplate.buildReReviewPrompt(
            job: job,
            diffText: "+let x = 1",
            changedFilesSnapshot: "### FILE: a.swift\n1: let x = 1"
        )
        #expect(reReviewPrompt.contains("Maintainer 反过度审查与边界校准准则"))
        #expect(reReviewPrompt.contains("原始目标是否真正达成"))
        #expect(reReviewPrompt.contains("合理能力边界与未实现特性扩展"))
        #expect(reReviewPrompt.contains("显式防卡死/防爆栈主动保护阈值"))
        #expect(reReviewPrompt.contains("未触碰的非生产辅助脚本与测试夹具微瑕"))
        #expect(reReviewPrompt.contains("强行传入内部保留符号或纠结异常文案的病态构造"))
        #expect(reReviewPrompt.contains("挖洞 KPI"))
        #expect(reReviewPrompt.contains("\"verdict\": \"APPROVE\""))
        #expect(reReviewPrompt.contains("`confidence` (`high`|`medium`)"))
        #expect(reReviewPrompt.contains("Surgical Fix"))

        let firstFixPrompt = SpawnTemplate.buildForkFixPrompt(job: job, parentDigest: nil)
        #expect(firstFixPrompt.contains("Surgical Fix"))
        #expect(firstFixPrompt.contains("最小局部精确改动"))
        #expect(firstFixPrompt.contains("次生回归"))

        let retryFixPrompt = SpawnTemplate.buildRetryPrompt(
            round: 2,
            blockingItems: [
                ReviewFindingItem(id: "R1", severity: "major", title: "实证缺陷", file: "a.swift", line: "1", why: "w", fix: "f")
            ],
            reviewSummary: "存在 1 项高置信阻断问题",
            clusterMode: .single,
            jobId: "mf-prompt01"
        )
        #expect(retryFixPrompt.contains("Surgical Fix"))
        #expect(retryFixPrompt.contains("最小局部精确改动"))
        #expect(retryFixPrompt.contains("次生回归"))
    }
}
