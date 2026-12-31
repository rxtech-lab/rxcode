import type { Locale } from "./config";

export type SiteMessages = {
  meta: {
    title: string;
    description: string;
    ogDescription: string;
    releaseTitle: string;
    releaseDescription: string;
    privacyTitle: string;
    privacyDescription: string;
    agreementTitle: string;
    agreementDescription: string;
  };
  nav: {
    workspace: string;
    why: string;
    remoteLinux: string;
    capabilities: string;
    workflow: string;
    scenarios: string;
    faq: string;
    releases: string;
    download: string;
    languageLabel: string;
    openMenu: string;
    closeMenu: string;
    homeAria: string;
    githubAria: string;
  };
  hero: {
    releaseSuffix: string;
    platforms: string;
    brandLine: string;
    titleLine2: string;
    titleUnderline: string;
    description: string;
    downloadCta: string;
    remoteCta: string;
    dmgMetaPrefix: string;
    dmgMetaSuffix: string;
    agentsActive: string;
    macTitle: string;
    macSub: string;
    linuxTitle: string;
    linuxSub: string;
    mobileTitle: string;
    mobileSub: string;
    screenshotAlt: string;
  };
  workspace: {
    title: string;
    views: readonly {
      id: string;
      label: string;
      file: string;
      caption: string;
    }[];
  };
  statement: {
    text: string;
  };
  remoteLinux: {
    badge: string;
    title: string;
    lead: string;
    guideCta: string;
    chapters: readonly {
      id: string;
      title: string;
      body: string;
    }[];
    visuals: {
      headlessBadge: string;
      macStatus: string;
      macSub: string;
      linuxStatus: string;
      linuxTitle: string;
      linuxSub: string;
      mobileSub: string;
      liveSessionLabel: string;
      liveSessionBody: string;
      waitingApproval: string;
      inspectDiff: string;
      approvePush: string;
      pairHeader: string;
      pairLine1: string;
      pairScan: string;
      pairCode: string;
      sshCardTitle: string;
      sshCardBody: string;
      permsCardTitle: string;
      permsCardBody: string;
      dockerHeader: string;
      dockerBadge: string;
      dockerEphemeral: string;
      dockerRows: readonly [string, string][];
      dockerGuarantee: string;
      terminalHeader: string;
      terminalBadge: string;
      terminalTitle: string;
      terminalNote: string;
      scheduleTitle: string;
      schedules: readonly string[];
      recoveryNote: string;
      recoveredBadge: string;
    };
  };
  capabilities: {
    title: string;
    lead: string;
    cards: readonly {
      name: string;
      color: string;
      task: string;
      body: string;
    }[];
    openCard: {
      name: string;
      task: string;
      body: string;
      cta: string;
      toolsLabel: string;
      tools: readonly string[];
    };
    stepsTitle: string;
    steps: readonly {
      color: string;
      title: string;
      body: string;
      file: string;
      alt: string;
    }[];
  };
  scenarios: {
    title: string;
    lead: string;
    examples: readonly {
      label: string;
      badge: string;
      ask: string;
      plan: readonly [string, string][];
      result: string;
    }[];
    faqTitle: string;
    faqs: readonly [string, string][];
    ctaBadge: string;
    ctaTitle: string;
    ctaBody: string;
    ctaDownload: string;
    ctaGithub: string;
  };
  footer: {
    releaseNotes: string;
    privacy: string;
    userAgreement: string;
    support: string;
    copyrightSuffix: string;
  };
  releasePage: {
    eyebrow: string;
    title: string;
    lead: string;
    downloadPrefix: string;
    latestLabel: string;
    allReleases: string;
    unavailableTitle: string;
    unavailableBody: string;
    downloadLatest: string;
    versionsLabel: string;
    prereleaseBadge: string;
    buildPrefix: string;
    download: string;
    viewOnGithub: string;
    noNotes: string;
  };
  legalPages: {
    privacyEyebrow: string;
    privacyTitle: string;
    agreementEyebrow: string;
    agreementTitle: string;
  };
};

const EN: SiteMessages = {
  meta: {
    title: "Flowcy Desktop — Your native coding agent workspace",
    description:
      "Run Claude Code, Codex, Antigravity, Cursor, OpenCode and local MLX models in one native app — on Mac, mobile, and a remote Linux runtime.",
    ogDescription:
      "Mac, Remote Linux Runtime & Mobile · Claude Code, Codex & ACP",
    releaseTitle: "Flowcy Desktop — Release Notes",
    releaseDescription:
      "Latest updates, features, and fixes for Flowcy Desktop on macOS.",
    privacyTitle: "Flowcy Desktop — Privacy Policy",
    privacyDescription:
      "How Flowcy Desktop handles local data, remote Linux runtimes, and mobile sync.",
    agreementTitle: "Flowcy Desktop — User Agreement",
    agreementDescription:
      "Terms for using Flowcy Desktop, connected providers, and sync services.",
  },
  nav: {
    workspace: "Workspace",
    why: "Why Flowcy Desktop",
    remoteLinux: "Remote Linux",
    capabilities: "Capabilities",
    workflow: "How it works",
    scenarios: "Workflows",
    faq: "FAQ",
    releases: "Releases",
    download: "Download",
    languageLabel: "Language",
    openMenu: "Open menu",
    closeMenu: "Close menu",
    homeAria: "Flowcy Desktop home",
    githubAria: "Flowcy Desktop on GitHub",
  },
  hero: {
    releaseSuffix: "is out",
    platforms: "macOS 26+ · iOS · Android · Linux",
    brandLine: "Flowcy Desktop,",
    titleLine2: "native coding",
    titleUnderline: "agent workspace",
    description:
      "Run Claude Code, Codex, Antigravity, OpenCode and local models in one native app. Keep coding on a remote Linux runtime — even with your Mac closed.",
    downloadCta: "Download for macOS",
    remoteCta: "Remote Linux Runtime",
    dmgMetaPrefix: "Free & open source",
    dmgMetaSuffix: "Apple Silicon DMG",
    agentsActive: "3 agents active",
    macTitle: "Mac App",
    macSub: "Native SwiftUI",
    linuxTitle: "Linux 24/7",
    linuxSub: "Mac lid closed",
    mobileTitle: "iOS & Android",
    mobileSub: "E2E encrypted",
    screenshotAlt: "Flowcy Desktop native macOS coding agent workspace",
  },
  workspace: {
    title: "Plan the big idea. Let your agents ship it.",
    views: [
      {
        id: "board",
        label: "Sprint board",
        file: "board",
        caption: "Drag tasks to run agents in isolated Git worktrees.",
      },
      {
        id: "workspace",
        label: "Agent chat",
        file: "workspace",
        caption: "Chat with Claude Code, Codex, ACP, and local models side by side.",
      },
      {
        id: "task-details",
        label: "Task details",
        file: "task-details",
        caption: "Keep plans, threads, diffs, and review status on every card.",
      },
      {
        id: "briefing",
        label: "Branch briefing",
        file: "briefing",
        caption: "Get clear written summaries for every branch you ship.",
      },
      {
        id: "schedules",
        label: "Schedules",
        file: "schedules",
        caption: "Run recurring prompts and hooks while you are away.",
      },
    ],
  },
  statement: {
    text: "Most coding tools trap agents inside one editor tab. Flowcy Desktop gives your team a native workspace — on Mac, on mobile, and on a remote Linux runtime that keeps shipping with the lid closed.",
  },
  remoteLinux: {
    badge: "Remote Linux Runtime",
    title: "Code remotely. Even when your Mac is closed.",
    lead: "Run a headless Linux runtime on Ubuntu or Debian. Your agents, Docker sandboxes, and schedules stay online 24/7.",
    guideCta: "Linux Runtime Guide",
    chapters: [
      {
        id: "lid-closed",
        title: "Close your Mac. Keep shipping.",
        body: "Systemd lingering keeps Claude Code, Codex, OpenCode, Gemini CLI, and Antigravity alive across logouts and reboots. Chat and approve from your phone anytime.",
      },
      {
        id: "ssh-pair",
        title: "One-click SSH setup & QR pairing",
        body: "Install over SSH from Mac or run three commands in a terminal. E2E encrypted relay pairs your devices in seconds with 6-digit verification.",
      },
      {
        id: "docker-sandbox",
        title: "Isolated Docker containers per job",
        body: "Every turn runs in an unprivileged container with only its repo mounted. Host SSH keys and Docker stay outside.",
      },
      {
        id: "terminals-recovery",
        title: "Live terminals, schedules & recovery",
        body: "Watch live terminals, approve OAuth or password prompts from mobile, run overnight schedules, and resume after restarts.",
      },
    ],
    visuals: {
      headlessBadge: "24/7 Headless",
      macStatus: "Sleeping",
      macSub: "Lid closed in backpack",
      linuxStatus: "Online",
      linuxTitle: "Linux Runtime",
      linuxSub: "Codex & Claude running",
      mobileSub: "Direct encrypted chat",
      liveSessionLabel: "Live session · orbit-api",
      liveSessionBody:
        "Fixed webhook retry backoff and added 14 tests. Ready to run npm test and push fix/retry-backoff.",
      waitingApproval: "Waiting for approval on iPhone",
      inspectDiff: "Inspect diff",
      approvePush: "Approve & push",
      pairHeader: "Install & pair in 60 seconds",
      pairLine1: "Enabled systemd lingering (runs after logout)",
      pairScan: "Scan QR or paste link in Flowcy Desktop",
      pairCode: "Verification code:",
      sshCardTitle: "Or set up over SSH",
      sshCardBody:
        "Enter your host on Mac — Flowcy Desktop checks Node, Python, Go, Docker, installs the runtime, and pairs.",
      permsCardTitle: "Granular permissions",
      permsCardBody:
        "Grant projects, execute, approve, or maintenance per paired device.",
      dockerHeader: "Job Isolation · Docker Sandbox",
      dockerBadge: "On by default",
      dockerEphemeral: "unprivileged · ephemeral",
      dockerRows: [
        ["Project workspace", "Mounted read/write at repo path"],
        ["Agent CLI & sessions", "Read-only with per-account state"],
        ["Package caches", "Persisted per project sandbox"],
        ["Host keys & Docker", "Blocked outside container"],
      ],
      dockerGuarantee:
        "Fail-closed: if Docker is down, Flowcy Desktop never falls back to running unsandboxed.",
      terminalHeader: "Terminals, Schedules & Recovery",
      terminalBadge: "Authoritative journal",
      terminalTitle: "Interactive Agent Terminal",
      terminalNote: "Passwords go straight to the terminal, never to the agent.",
      scheduleTitle: "Overnight Schedules",
      schedules: [
        "02:00 — Dependency audit",
        "07:30 — Branch briefing",
        "On reboot — Auto-resume chat",
      ],
      recoveryNote: "Server rebooted mid-turn? Send a message to resume with full context.",
      recoveredBadge: "Recovered",
    },
  },
  capabilities: {
    title: "Everything your coding agents need",
    lead: "Sprint boards, multi-agent routing, E2E mobile sync, local Apple Silicon models, and Git guardrails in one fast app.",
    cards: [
      {
        name: "Sprint Board",
        color: "#ffda48",
        task: "Plan once, run in parallel",
        body: "Drag a card to In Progress to launch an agent in its own Git worktree with automatic checks before review.",
      },
      {
        name: "Agent Routing",
        color: "#9cc6ff",
        task: "Right model for every task",
        body: "Mix Claude Code, Codex, Antigravity, Cursor, OpenCode, Gemini CLI, and local models in one project.",
      },
      {
        name: "Mobile Companion",
        color: "#b4f36b",
        task: "Approve from your pocket",
        body: "Native iOS and Android apps pair over E2E encrypted sync. Approve tool calls, read diffs, and start voice calls.",
      },
      {
        name: "Local AI Studio",
        color: "#ffa48f",
        task: "Private MLX & GGUF models",
        body: "Run Hugging Face models offline on Apple Silicon with MLX Swift, llama.cpp, and built-in media studios.",
      },
      {
        name: "Hooks & Briefings",
        color: "#cdbcff",
        task: "Guardrails on every commit",
        body: "Run Before Commit hooks, Flowcy Lint, and scheduled tasks with clear branch briefings before merging.",
      },
    ],
    openCard: {
      name: "Open & Extensible",
      task: "MCP servers, skills & extensions",
      body: "Connect any MCP server, install skills from the marketplace, or build native workspace extensions.",
      cta: "Explore on GitHub",
      toolsLabel: "Connected Tools",
      tools: [
        "IDE Browser & Previews",
        "Docker & Kubernetes",
        "GitHub & CI Status",
        "Custom MCP & Skills",
      ],
    },
    stepsTitle: "From rough idea to merged PR",
    steps: [
      {
        color: "#ffda48",
        title: "1. Plan the story",
        body: "Turn notes into structured tasks, link dependencies, and assign an agent to each card.",
        file: "board",
        alt: "Sprint board planning in Flowcy Desktop",
      },
      {
        color: "#b4f36b",
        title: "2. Run on Mac or Linux",
        body: "Launch agents in Git worktrees on Mac — or inside Docker sandboxes on your remote Linux server.",
        file: "workspace",
        alt: "Agent chat streaming in Flowcy Desktop",
      },
      {
        color: "#ffa48f",
        title: "3. Review & ship anywhere",
        body: "Read the branch briefing, inspect diffs, approve commands from your phone, and open the PR.",
        file: "briefing",
        alt: "Branch briefing review in Flowcy Desktop",
      },
    ],
  },
  scenarios: {
    title: "One workspace, every workflow",
    lead: "Coordinate coding agents across Mac, mobile, and your headless Linux runtime.",
    examples: [
      {
        label: "Mac Closed · Linux Runtime",
        badge: "Remote Linux · Ubuntu ARM64",
        ask: "Fix the flaky Stripe webhook test on our Linux server and open a PR while I am on the train.",
        plan: [
          ["Mount repo in isolated Docker container", "Linux Runtime"],
          ["Fix idempotency race condition", "Codex"],
          ["Run tests & push after iPhone approval", "Claude Code"],
        ],
        result:
          "Patched 2 files, 64/64 tests passed in node:22-bookworm, and PR #418 is ready — MacBook stayed closed.",
      },
      {
        label: "Parallel Sprint",
        badge: "Mac · 3 Git Worktrees",
        ask: "Split v2.0 into UI redesign, migration tests, and release notes in parallel.",
        plan: [
          ["Create 3 Git worktrees from main", "Flowcy Desktop"],
          ["Build landing page & tests", "Antigravity"],
          ["Verify builds & publish briefing", "Auto Review"],
        ],
        result:
          "All three worktrees passed with zero conflicts. Branch briefing and diffs are ready for review.",
      },
      {
        label: "Offline Local AI",
        badge: "Apple Silicon · MLX Swift",
        ask: "Audit this private finance module for SQL injection completely offline.",
        plan: [
          ["Load Qwen3-Coder-MLX locally", "Flowcy Agent"],
          ["Scan query builders & bindings", "Local Agent"],
          ["Patch & verify locally", "Flowcy Lint"],
        ],
        result:
          "Patched 1 unparameterized filter in reports.ts and verified with tests — zero bytes left your Mac.",
      },
    ],
    faqTitle: "Common questions",
    faqs: [
      [
        "Can Flowcy Desktop code remotely when my Mac is closed?",
        "Yes. Install the headless Linux runtime on Ubuntu or Debian (ARM64/x86_64). Systemd lingering keeps it online 24/7, and your phone or Mac connects directly over E2E encrypted sync.",
      ],
      [
        "Which AI coding agents are supported?",
        "Claude Code, Codex, Antigravity, Cursor, OpenCode, Gemini CLI, GitHub Copilot, Qwen Code, Kimi CLI, any ACP client, and local Hugging Face MLX / GGUF models.",
      ],
      [
        "How does Docker job isolation work?",
        "Each remote job runs in an ephemeral unprivileged Docker container with only its project mounted. Host SSH keys and the Docker socket stay outside.",
      ],
      [
        "Is mobile sync end-to-end encrypted?",
        "Yes. Devices verify a 6-digit code and exchange encrypted payloads over LAN or relay. The relay only forwards ciphertext.",
      ],
      [
        "Is Flowcy Desktop free and open source?",
        "Yes. Free and open source on GitHub — bring your own agent subscriptions or run local models offline.",
      ],
    ],
    ctaBadge: "macOS 26+ · iOS · Android · Linux Runtime",
    ctaTitle: "Give your agents their workspace.",
    ctaBody:
      "Download Flowcy Desktop for macOS, pair your phone, and connect a remote Linux runtime in minutes.",
    ctaDownload: "Download for macOS",
    ctaGithub: "Star on GitHub",
  },
  footer: {
    releaseNotes: "Release Notes",
    privacy: "Privacy",
    userAgreement: "User Agreement",
    support: "Support",
    copyrightSuffix: "Flowcy Desktop. Built for speed.",
  },
  releasePage: {
    eyebrow: "Changelog",
    title: "What's new in Flowcy Desktop",
    lead: "Latest features, improvements, and fixes for Flowcy Desktop on macOS.",
    downloadPrefix: "Download",
    latestLabel: "latest",
    allReleases: "All releases on GitHub",
    unavailableTitle: "Release notes are temporarily unavailable",
    unavailableBody:
      "We couldn't reach GitHub just now. Grab the latest build or check back shortly.",
    downloadLatest: "Download latest build",
    versionsLabel: "Versions",
    prereleaseBadge: "Pre-release",
    buildPrefix: "Build",
    download: "Download",
    viewOnGithub: "View on GitHub",
    noNotes: "No release notes provided for this build.",
  },
  legalPages: {
    privacyEyebrow: "Privacy",
    privacyTitle: "Privacy Policy",
    agreementEyebrow: "Agreement",
    agreementTitle: "User Agreement",
  },
};

const ZH_CN: SiteMessages = {
  meta: {
    title: "Flowcy Desktop — 原生 AI 编程智能体工作区",
    description:
      "在一个原生应用里协同运行 Claude Code、Codex、Antigravity、Cursor、OpenCode 与本地 MLX 模型，支持 Mac、手机及远程 Linux 运行时。",
    ogDescription:
      "Mac、远程 Linux 运行时与移动端 · Claude Code、Codex 与 ACP",
    releaseTitle: "Flowcy Desktop — 更新日志",
    releaseDescription: "Flowcy Desktop macOS 版的最新功能、改进与修复。",
    privacyTitle: "Flowcy Desktop — 隐私政策",
    privacyDescription:
      "了解 Flowcy Desktop 如何处理本地数据、远程 Linux 运行时与移动端同步。",
    agreementTitle: "Flowcy Desktop — 用户协议",
    agreementDescription:
      "使用 Flowcy Desktop、第三方模型服务与加密同步的相关条款。",
  },
  nav: {
    workspace: "工作区",
    why: "为何选择",
    remoteLinux: "远程 Linux",
    capabilities: "核心能力",
    workflow: "工作流程",
    scenarios: "使用场景",
    faq: "常见问题",
    releases: "更新日志",
    download: "下载",
    languageLabel: "语言",
    openMenu: "打开菜单",
    closeMenu: "关闭菜单",
    homeAria: "Flowcy Desktop 首页",
    githubAria: "Flowcy Desktop GitHub 仓库",
  },
  hero: {
    releaseSuffix: "已发布",
    platforms: "macOS 26+ · iOS · Android · Linux",
    brandLine: "Flowcy Desktop，",
    titleLine2: "原生编程",
    titleUnderline: "智能体工作区",
    description:
      "在一个原生应用中同时调度 Claude Code、Codex、Antigravity、OpenCode 与本地模型。搭配远程 Linux 运行时，合上 Mac 也能持续编码。",
    downloadCta: "下载 macOS 版",
    remoteCta: "远程 Linux 运行时",
    dmgMetaPrefix: "免费开源",
    dmgMetaSuffix: "Apple Silicon DMG",
    agentsActive: "3 个智能体运行中",
    macTitle: "Mac 应用",
    macSub: "原生 SwiftUI",
    linuxTitle: "Linux 24/7",
    linuxSub: "合盖也能跑",
    mobileTitle: "iOS & Android",
    mobileSub: "端到端加密",
    screenshotAlt: "Flowcy Desktop 原生 macOS 编程智能体工作区",
  },
  workspace: {
    title: "规划大方向，让智能体去交付。",
    views: [
      {
        id: "board",
        label: "冲刺看板",
        file: "board",
        caption: "拖动任务卡片，在独立 Git Worktree 中并行启动智能体。",
      },
      {
        id: "workspace",
        label: "智能体对话",
        file: "workspace",
        caption: "并排使用 Claude Code、Codex、ACP 与本地模型对话。",
      },
      {
        id: "task-details",
        label: "任务详情",
        file: "task-details",
        caption: "每张卡片完整保留计划、对话记录、代码差异与审核状态。",
      },
      {
        id: "briefing",
        label: "分支简报",
        file: "briefing",
        caption: "为每个即将合并的分支自动生成清晰简报。",
      },
      {
        id: "schedules",
        label: "定时任务",
        file: "schedules",
        caption: "离线期间自动运行定时提示词与钩子检查。",
      },
    ],
  },
  statement: {
    text: "大多数工具把智能体困在单个编辑器标签页里。Flowcy Desktop 打造统一原生工作区——覆盖 Mac、手机，以及合上电脑仍 24 小时在线的远程 Linux 运行时。",
  },
  remoteLinux: {
    badge: "远程 Linux 运行时",
    title: "合上 Mac，依然随时远程编码。",
    lead: "在 Ubuntu 或 Debian 服务器上运行无头 Linux 运行时，智能体、Docker 沙盒与定时任务全天候在线。",
    guideCta: "查看 Linux 运行时文档",
    chapters: [
      {
        id: "lid-closed",
        title: "合盖不中断，随时随地交付",
        body: "通过 systemd 用户驻留保持 Claude Code、Codex、OpenCode、Gemini CLI 与 Antigravity 在线，直接用手机对话并审批。",
      },
      {
        id: "ssh-pair",
        title: "一键 SSH 部署与扫码配对",
        body: "在 Mac 上通过 SSH 一键安装，或在终端运行三条命令。端到端加密中继加 6 位校验码，秒级完成配对。",
      },
      {
        id: "docker-sandbox",
        title: "每次任务独立 Docker 沙盒",
        body: "默认在非特权容器中运行，仅挂载当前项目目录，宿主机 SSH 密钥与 Docker 套接字完全隔离。",
      },
      {
        id: "terminals-recovery",
        title: "实时终端、定时任务与断线恢复",
        body: "实时查看智能体终端、在手机上安全完成密码或 OAuth 登录，服务器重启后也能自动续接上下文。",
      },
    ],
    visuals: {
      headlessBadge: "24/7 后台运行",
      macStatus: "休眠中",
      macSub: "电脑合盖放包里",
      linuxStatus: "在线",
      linuxTitle: "Linux 运行时",
      linuxSub: "Codex 与 Claude 运行中",
      mobileSub: "端到端加密直连",
      liveSessionLabel: "实时会话 · orbit-api",
      liveSessionBody:
        "已修复 Webhook 重试退避并新增 14 项测试，准备运行 npm test 并推送 fix/retry-backoff。",
      waitingApproval: "等待 iPhone 确认审批",
      inspectDiff: "查看变更",
      approvePush: "批准并推送",
      pairHeader: "60 秒完成安装与配对",
      pairLine1: "已开启 systemd 用户驻留（退出登录后继续运行）",
      pairScan: "在 Flowcy Desktop 中扫码或粘贴链接",
      pairCode: "配对校验码：",
      sshCardTitle: "或直接通过 SSH 安装",
      sshCardBody:
        "在 Mac 输入服务器地址，自动检测 Node、Python、Go 与 Docker，安装运行时并配对。",
      permsCardTitle: "精细化设备权限",
      permsCardBody: "按设备独立授予项目、执行、审批或维护权限。",
      dockerHeader: "任务隔离 · Docker 沙盒",
      dockerBadge: "默认开启",
      dockerEphemeral: "非特权 · 用后即毁",
      dockerRows: [
        ["项目工作区", "按原路径读写挂载"],
        ["智能体与会话", "只读挂载，账号隔离"],
        ["依赖缓存", "按项目沙盒持久化"],
        ["宿主机密钥与 Docker", "容器外严格阻隔"],
      ],
      dockerGuarantee:
        "安全兜底：Docker 不可用时绝不静默降级为无沙盒运行。",
      terminalHeader: "实时终端、定时任务与恢复",
      terminalBadge: "权威运行日志",
      terminalTitle: "交互式智能体终端",
      terminalNote: "密码直接送入终端，智能体完全不可见。",
      scheduleTitle: "夜间定时任务",
      schedules: [
        "02:00 — 依赖安全审计",
        "07:30 — 发布分支简报",
        "重启后 — 自动恢复会话",
      ],
      recoveryNote: "服务器中途重启？发送下一条消息即可带完整上下文继续。",
      recoveredBadge: "已恢复",
    },
  },
  capabilities: {
    title: "编程智能体所需的一切",
    lead: "冲刺看板、多智能体路由、端到端移动同步、Apple Silicon 本地模型与 Git 护栏，尽在一个轻快应用。",
    cards: [
      {
        name: "冲刺看板",
        color: "#ffda48",
        task: "一次规划，并行执行",
        body: "将任务拖入进行中，自动在独立 Git Worktree 启动智能体，并在提交审核前自动验收。",
      },
      {
        name: "智能体路由",
        color: "#9cc6ff",
        task: "为每个任务匹配最佳模型",
        body: "在同一项目中自由组合 Claude Code、Codex、Antigravity、Cursor、OpenCode、Gemini CLI 与本地模型。",
      },
      {
        name: "移动端伴侣",
        color: "#b4f36b",
        task: "口袋里的远程审批",
        body: "原生 iOS 与 Android 应用通过端到端加密连接 Mac 或 Linux，随时审批命令、看 Diff 与语音通话。",
      },
      {
        name: "本地 AI 工作室",
        color: "#ffa48f",
        task: "私有 MLX 与 GGUF 模型",
        body: "在 Apple Silicon 上通过 MLX Swift 与 llama.cpp 离线运行 Hugging Face 模型，并内置媒体工作室。",
      },
      {
        name: "钩子与简报",
        color: "#cdbcff",
        task: "每次提交都有安全护栏",
        body: "内置提交前检查、Flowcy Lint 与定时任务，合并前自动产出分支简报。",
      },
    ],
    openCard: {
      name: "开放且可扩展",
      task: "MCP 服务器、技能与扩展",
      body: "接入任意 MCP 服务、从市场安装技能，或编写原生工作区扩展。",
      cta: "前往 GitHub 探索",
      toolsLabel: "内置与扩展工具",
      tools: [
        "内置浏览器与实时预览",
        "Docker 与 Kubernetes",
        "GitHub 与 CI 状态",
        "自定义 MCP 与技能",
      ],
    },
    stepsTitle: "从灵感到合并 PR",
    steps: [
      {
        color: "#ffda48",
        title: "1. 拆解需求",
        body: "将笔记转为结构化任务、串联依赖关系，并为每张卡片指派对应智能体。",
        file: "board",
        alt: "Flowcy Desktop 冲刺看板规划",
      },
      {
        color: "#b4f36b",
        title: "2. 在 Mac 或 Linux 运行",
        body: "在 Mac 的 Git Worktree 中并行开发，或在远程 Linux 的 Docker 沙盒里 24 小时执行。",
        file: "workspace",
        alt: "Flowcy Desktop 智能体流式对话",
      },
      {
        color: "#ffa48f",
        title: "3. 随时审查并发布",
        body: "阅读分支简报、检视代码差异、在手机上批准最终命令并创建 Pull Request。",
        file: "briefing",
        alt: "Flowcy Desktop 分支简报审查",
      },
    ],
  },
  scenarios: {
    title: "一个工作区，适配每种流程",
    lead: "在 Mac、手机与无头 Linux 运行时之间无缝协同编程智能体。",
    examples: [
      {
        label: "合盖 · Linux 运行时",
        badge: "远程 Linux · Ubuntu ARM64",
        ask: "在 Linux 服务器上修好偶发失败的 Stripe Webhook 测试，我在高铁上审批后直接提 PR。",
        plan: [
          ["在隔离 Docker 容器中挂载仓库", "Linux 运行时"],
          ["定位并修复幂等性竞态问题", "Codex"],
          ["iPhone 批准后运行测试并推送", "Claude Code"],
        ],
        result:
          "已修复 2 个文件，64 项测试在 node:22-bookworm 全部通过，PR #418 已就绪——全程未打开 MacBook。",
      },
      {
        label: "并行冲刺",
        badge: "Mac · 3 个 Git Worktree",
        ask: "将 v2.0 拆为页面改版、迁移测试与更新日志三个任务并行推进。",
        plan: [
          ["从 main 创建 3 个独立 Worktree", "Flowcy Desktop"],
          ["实现着陆页与自动化测试", "Antigravity"],
          ["构建校验并发布分支简报", "自动审查"],
        ],
        result:
          "三个分支全部构建通过且零冲突，分支简报与 Diff 汇总已置顶。",
      },
      {
        label: "离线本地 AI",
        badge: "Apple Silicon · MLX Swift",
        ask: "完全离线审计这个内部财务模块的 SQL 注入风险。",
        plan: [
          ["本地加载 Qwen3-Coder-MLX", "Flowcy Agent"],
          ["扫描查询拼接与参数绑定", "本地智能体"],
          ["修复并运行本地测试验证", "Flowcy Lint"],
        ],
        result:
          "已在 reports.ts 修复 1 处未参数化过滤条件并通过测试，零数据离开本机。",
      },
    ],
    faqTitle: "常见问题",
    faqs: [
      [
        "Mac 合上盖子后真的还能远程写代码吗？",
        "可以。在任意 Ubuntu 或 Debian（ARM64/x86_64）服务器上安装无头 Linux 运行时，systemd 驻留让其 24/7 在线，手机与 Mac 通过端到端加密直连。",
      ],
      [
        "支持哪些 AI 编程智能体？",
        "支持 Claude Code、Codex、Antigravity、Cursor、OpenCode、Gemini CLI、GitHub Copilot、Qwen Code、Kimi CLI、任意 ACP 客户端以及本地 MLX/GGUF 模型。",
      ],
      [
        "远程 Linux 的 Docker 隔离如何运作？",
        "每次远程任务都在用后即毁的非特权 Docker 容器中运行，仅挂载当前项目目录，宿主机密钥与 Docker 套接字完全隔绝。",
      ],
      [
        "移动端同步是否端到端加密？",
        "是的。配对时通过 6 位验证码校验身份，局域网直连或中继传输均为端到端密文，中继服务器无法读取代码或对话。",
      ],
      [
        "Flowcy Desktop 免费开源吗？",
        "是的，已在 GitHub 免费开源。直接使用你现有的智能体订阅或离线运行本地模型。",
      ],
    ],
    ctaBadge: "macOS 26+ · iOS · Android · Linux 运行时",
    ctaTitle: "给你的智能体一个专属工作区。",
    ctaBody:
      "下载 Flowcy Desktop，配对手机，几分钟即可接入远程 Linux 运行时。",
    ctaDownload: "下载 macOS 版",
    ctaGithub: "在 GitHub 加星",
  },
  footer: {
    releaseNotes: "更新日志",
    privacy: "隐私政策",
    userAgreement: "用户协议",
    support: "支持",
    copyrightSuffix: "Flowcy Desktop. 为速度而生。",
  },
  releasePage: {
    eyebrow: "更新日志",
    title: "Flowcy Desktop 最新动态",
    lead: "Flowcy Desktop macOS 版的新功能、性能改进与问题修复。",
    downloadPrefix: "下载",
    latestLabel: "最新版",
    allReleases: "查看 GitHub 全部版本",
    unavailableTitle: "暂时无法获取更新日志",
    unavailableBody: "当前无法连接 GitHub，你仍可直接下载最新版本。",
    downloadLatest: "下载最新版本",
    versionsLabel: "版本列表",
    prereleaseBadge: "预览版",
    buildPrefix: "构建",
    download: "下载",
    viewOnGithub: "在 GitHub 查看",
    noNotes: "此版本暂无更新说明。",
  },
  legalPages: {
    privacyEyebrow: "隐私",
    privacyTitle: "隐私政策",
    agreementEyebrow: "协议",
    agreementTitle: "用户协议",
  },
};

const ZH_HK: SiteMessages = {
  meta: {
    title: "Flowcy Desktop — 原生 AI 編程智能體工作區",
    description:
      "喺一個原生應用程式內協同運行 Claude Code、Codex、Antigravity、Cursor、OpenCode 同本地 MLX 模型，支援 Mac、手機及遠端 Linux 執行環境。",
    ogDescription:
      "Mac、遠端 Linux 執行環境及流動端 · Claude Code、Codex 與 ACP",
    releaseTitle: "Flowcy Desktop — 版本更新日誌",
    releaseDescription: "Flowcy Desktop macOS 版嘅最新功能、改進與修復。",
    privacyTitle: "Flowcy Desktop — 私隱政策",
    privacyDescription:
      "了解 Flowcy Desktop 點樣處理本地資料、遠端 Linux 執行環境同流動端同步。",
    agreementTitle: "Flowcy Desktop — 用戶協議",
    agreementDescription:
      "使用 Flowcy Desktop、第三方模型服務與加密同步嘅相關條款。",
  },
  nav: {
    workspace: "工作區",
    why: "為何選擇",
    remoteLinux: "遠端 Linux",
    capabilities: "核心功能",
    workflow: "工作流程",
    scenarios: "應用場景",
    faq: "常見問題",
    releases: "更新日誌",
    download: "下載",
    languageLabel: "語言",
    openMenu: "開啟選單",
    closeMenu: "關閉選單",
    homeAria: "Flowcy Desktop 主頁",
    githubAria: "Flowcy Desktop GitHub 倉庫",
  },
  hero: {
    releaseSuffix: "經已推出",
    platforms: "macOS 26+ · iOS · Android · Linux",
    brandLine: "Flowcy Desktop，",
    titleLine2: "原生編程",
    titleUnderline: "智能體工作區",
    description:
      "喺一個原生 App 內同時指揮 Claude Code、Codex、Antigravity、OpenCode 同本地模型。配合遠端 Linux 執行環境，熄咗 Mac 一樣照常寫 Code。",
    downloadCta: "下載 macOS 版",
    remoteCta: "遠端 Linux 執行環境",
    dmgMetaPrefix: "免費開源",
    dmgMetaSuffix: "Apple Silicon DMG",
    agentsActive: "3 個智能體運行中",
    macTitle: "Mac 應用",
    macSub: "原生 SwiftUI",
    linuxTitle: "Linux 24/7",
    linuxSub: "合蓋照常運行",
    mobileTitle: "iOS & Android",
    mobileSub: "端對端加密",
    screenshotAlt: "Flowcy Desktop 原生 macOS 編程智能體工作區",
  },
  workspace: {
    title: "規劃大方向，交俾智能體交付。",
    views: [
      {
        id: "board",
        label: "衝刺看板",
        file: "board",
        caption: "拖動任務卡，喺獨立 Git Worktree 並行啟動智能體。",
      },
      {
        id: "workspace",
        label: "智能體對話",
        file: "workspace",
        caption: "並排同 Claude Code、Codex、ACP 及本地模型對話。",
      },
      {
        id: "task-details",
        label: "任務詳情",
        file: "task-details",
        caption: "每張卡片保留完整計劃、對話記錄、Diff 同檢視狀態。",
      },
      {
        id: "briefing",
        label: "分支簡報",
        file: "briefing",
        caption: "為每個準備合併嘅分支自動整理清晰簡報。",
      },
      {
        id: "schedules",
        label: "排程任務",
        file: "schedules",
        caption: "離開電腦期間自動執行排程指令同檢查。",
      },
    ],
  },
  statement: {
    text: "大部分工具將智能體困喺單一編輯器分頁內。Flowcy Desktop 為你打造統一原生工作區——橫跨 Mac、手機，以及合上電腦依然 24 小時在線嘅遠端 Linux 執行環境。",
  },
  remoteLinux: {
    badge: "遠端 Linux 執行環境",
    title: "合上 Mac，依然隨時遠端寫 Code。",
    lead: "喺 Ubuntu 或 Debian 伺服器運行無頭 Linux 執行環境，智能體、Docker 沙盒同排程全天候在線。",
    guideCta: "查看 Linux 執行環境指南",
    chapters: [
      {
        id: "lid-closed",
        title: "合蓋唔中斷，隨時繼續交付",
        body: "透過 systemd 駐留保持 Claude Code、Codex、OpenCode、Gemini CLI 同 Antigravity 在線，直接用手機對話同批准。",
      },
      {
        id: "ssh-pair",
        title: "一鍵 SSH 安裝與 QR 配對",
        body: "喺 Mac 經 SSH 一鍵部署，或喺終端機執行三條指令。端對端加密中繼配合 6 位驗證碼，幾秒完成配對。",
      },
      {
        id: "docker-sandbox",
        title: "每次任務獨立 Docker 沙盒",
        body: "預設於非特權容器內運行，只掛載當前專案目錄，主機 SSH 金鑰同 Docker 完全隔離。",
      },
      {
        id: "terminals-recovery",
        title: "即時終端機、排程與斷線恢復",
        body: "即時檢視智能體終端機、喺手機安全輸入密碼或 OAuth 授權，伺服器重啟後亦自動接續對話。",
      },
    ],
    visuals: {
      headlessBadge: "24/7 背景運行",
      macStatus: "休眠中",
      macSub: "電腦合蓋放背囊",
      linuxStatus: "在線",
      linuxTitle: "Linux 執行環境",
      linuxSub: "Codex 及 Claude 運行中",
      mobileSub: "端對端加密直連",
      liveSessionLabel: "即時會話 · orbit-api",
      liveSessionBody:
        "已修復 Webhook 重試退避並新增 14 項測試，準備執行 npm test 並推送 fix/retry-backoff。",
      waitingApproval: "等待 iPhone 確認批准",
      inspectDiff: "檢視改動",
      approvePush: "批准並推送",
      pairHeader: "60 秒完成安裝及配對",
      pairLine1: "已啟用 systemd 駐留（登出後繼續運行）",
      pairScan: "喺 Flowcy Desktop 掃描 QR 或貼上連結",
      pairCode: "驗證碼：",
      sshCardTitle: "或直接經 SSH 部署",
      sshCardBody:
        "喺 Mac 輸入伺服器地址，自動檢查 Node、Python、Go 與 Docker，完成安裝並配對。",
      permsCardTitle: "精細裝置權限",
      permsCardBody: "按裝置獨立授予專案、執行、批准或維護權限。",
      dockerHeader: "任務隔離 · Docker 沙盒",
      dockerBadge: "預設開啟",
      dockerEphemeral: "非特權 · 用完即棄",
      dockerRows: [
        ["專案工作區", "按原路徑讀寫掛載"],
        ["智能體與會話", "唯讀掛載，帳號獨立"],
        ["套件快取", "按專案沙盒保留"],
        ["主機金鑰與 Docker", "容器外完全封鎖"],
      ],
      dockerGuarantee:
        "安全保障：Docker 停止時絕唔會靜默降級為無沙盒運行。",
      terminalHeader: "終端機、排程與恢復",
      terminalBadge: "權威執行日誌",
      terminalTitle: "互動式智能體終端機",
      terminalNote: "密碼直接傳入終端機，智能體無法讀取。",
      scheduleTitle: "夜間排程任務",
      schedules: [
        "02:00 — 套件安全審計",
        "07:30 — 發佈分支簡報",
        "重啟後 — 自動恢復對話",
      ],
      recoveryNote: "伺服器中途重啟？發送下一條訊息即可帶完整上下文繼續。",
      recoveredBadge: "已恢復",
    },
  },
  capabilities: {
    title: "編程智能體需要嘅一切",
    lead: "衝刺看板、多智能體路由、端對端流動同步、Apple Silicon 本地模型同 Git 護欄，集合於一個極速應用。",
    cards: [
      {
        name: "衝刺看板",
        color: "#ffda48",
        task: "一次規劃，並行推進",
        body: "將任務拖入進行中，自動喺獨立 Git Worktree 啟動智能體，並於審核前自動驗證。",
      },
      {
        name: "智能體路由",
        color: "#9cc6ff",
        task: "每個任務配搭最佳模型",
        body: "喺同一專案自由配搭 Claude Code、Codex、Antigravity、Cursor、OpenCode、Gemini CLI 與本地模型。",
      },
      {
        name: "流動端伴侶",
        color: "#b4f36b",
        task: "袋住隨時批准",
        body: "原生 iOS 同 Android App 經端對端加密連接 Mac 或 Linux，隨時批准指令、睇 Diff 同語音通話。",
      },
      {
        name: "本地 AI 工作室",
        color: "#ffa48f",
        task: "私密 MLX 與 GGUF 模型",
        body: "喺 Apple Silicon 透過 MLX Swift 與 llama.cpp 離線運行 Hugging Face 模型，兼備多媒體工作室。",
      },
      {
        name: "鉤子與簡報",
        color: "#cdbcff",
        task: "每次 Commit 都有護欄",
        body: "內置 Commit 前檢查、Flowcy Lint 與排程任務，合併前自動產出分支簡報。",
      },
    ],
    openCard: {
      name: "開放兼可擴展",
      task: "MCP 伺服器、技能與擴充",
      body: "連接任何 MCP 服務、由市集安裝技能，或編寫原生工作區擴充。",
      cta: "前往 GitHub 探索",
      toolsLabel: "內置與擴充工具",
      tools: [
        "內置瀏覽器與即時預覽",
        "Docker 與 Kubernetes",
        "GitHub 與 CI 狀態",
        "自訂 MCP 與技能",
      ],
    },
    stepsTitle: "由構思到合併 PR",
    steps: [
      {
        color: "#ffda48",
        title: "1. 規劃任務",
        body: "將筆記轉為結構化任務、設定先後依賴，並為每張卡片指派智能體。",
        file: "board",
        alt: "Flowcy Desktop 衝刺看板規劃",
      },
      {
        color: "#b4f36b",
        title: "2. 喺 Mac 或 Linux 運行",
        body: "喺 Mac 嘅 Git Worktree 並行開發，或於遠端 Linux 嘅 Docker 沙盒全天候執行。",
        file: "workspace",
        alt: "Flowcy Desktop 智能體即時對話",
      },
      {
        color: "#ffa48f",
        title: "3. 隨時檢視並發佈",
        body: "閱讀分支簡報、檢查程式碼改動、喺手機批准最終指令並開啟 PR。",
        file: "briefing",
        alt: "Flowcy Desktop 分支簡報檢視",
      },
    ],
  },
  scenarios: {
    title: "一個工作區，配合各種流程",
    lead: "橫跨 Mac、手機同無頭 Linux 執行環境，流暢協調你嘅編程智能體。",
    examples: [
      {
        label: "合蓋 · Linux 執行環境",
        badge: "遠端 Linux · Ubuntu ARM64",
        ask: "喺 Linux 伺服器修復間歇失敗嘅 Stripe Webhook 測試，我搭車期間批准後直接開 PR。",
        plan: [
          ["於隔離 Docker 容器掛載倉庫", "Linux 執行環境"],
          ["修復冪等性競態問題", "Codex"],
          ["iPhone 批准後執行測試並推送", "Claude Code"],
        ],
        result:
          "已修復 2 個檔案，64 項測試喺 node:22-bookworm 全部通過，PR #418 已就緒——全程無開過 MacBook。",
      },
      {
        label: "並行衝刺",
        badge: "Mac · 3 個 Git Worktree",
        ask: "將 v2.0 拆為介面改版、遷移測試同更新日誌三條線並行完成。",
        plan: [
          ["由 main 建立 3 個獨立 Worktree", "Flowcy Desktop"],
          ["完成主頁設計與測試", "Antigravity"],
          ["驗證建置並發佈分支簡報", "自動檢視"],
        ],
        result:
          "三個 Worktree 全部通過建置與測試且零衝突，分支簡報同 Diff 已置頂。",
      },
      {
        label: "離線本地 AI",
        badge: "Apple Silicon · MLX Swift",
        ask: "完全離線審計呢個內部財務模組有無 SQL 注入風險。",
        plan: [
          ["本地載入 Qwen3-Coder-MLX", "Flowcy Agent"],
          ["掃描查詢組裝與參數綁定", "本地智能體"],
          ["修補並以本地測試驗證", "Flowcy Lint"],
        ],
        result:
          "已於 reports.ts 修補 1 處未參數化過濾條件並通過測試，零資料離開本機。",
      },
    ],
    faqTitle: "常見問題",
    faqs: [
      [
        "Mac 合蓋之後真係可以繼續遠端寫 Code？",
        "可以。喺 Ubuntu 或 Debian（ARM64/x86_64）伺服器安裝無頭 Linux 執行環境，systemd 駐留保持 24/7 在線，手機同 Mac 經端對端加密直連。",
      ],
      [
        "支援邊啲 AI 編程智能體？",
        "支援 Claude Code、Codex、Antigravity、Cursor、OpenCode、Gemini CLI、GitHub Copilot、Qwen Code、Kimi CLI、任何 ACP 用戶端，以及本地 MLX/GGUF 模型。",
      ],
      [
        "遠端 Linux 嘅 Docker 任務隔離係點運作？",
        "每次遠端任務都喺用完即棄嘅非特權 Docker 容器內運行，只掛載當前專案，主機金鑰與 Docker 套接字保持喺容器之外。",
      ],
      [
        "流動端同步係咪端對端加密？",
        "係。裝置之間會核對 6 位驗證碼，經區網或中繼傳輸全部加密，中繼伺服器只會轉發密文。",
      ],
      [
        "Flowcy Desktop 免費開源嗎？",
        "係，於 GitHub 免費開源。直接連接你現有嘅智能體訂閱，或者離線運行本地模型。",
      ],
    ],
    ctaBadge: "macOS 26+ · iOS · Android · Linux 執行環境",
    ctaTitle: "俾你嘅智能體一個專屬工作區。",
    ctaBody:
      "下載 Flowcy Desktop，配對手機，幾分鐘內連接遠端 Linux 執行環境。",
    ctaDownload: "下載 macOS 版",
    ctaGithub: "喺 GitHub 加星",
  },
  footer: {
    releaseNotes: "更新日誌",
    privacy: "私隱政策",
    userAgreement: "用戶協議",
    support: "支援",
    copyrightSuffix: "Flowcy Desktop. 為速度而生。",
  },
  releasePage: {
    eyebrow: "更新日誌",
    title: "Flowcy Desktop 最新動態",
    lead: "Flowcy Desktop macOS 版嘅最新功能、改進與修復。",
    downloadPrefix: "下載",
    latestLabel: "最新版",
    allReleases: "查看 GitHub 全部版本",
    unavailableTitle: "暫時未能載入更新日誌",
    unavailableBody: "目前無法連接 GitHub，你仍可直接下載最新版本。",
    downloadLatest: "下載最新版本",
    versionsLabel: "版本列表",
    prereleaseBadge: "預覽版",
    buildPrefix: "建置",
    download: "下載",
    viewOnGithub: "喺 GitHub 查看",
    noNotes: "此版本暫無更新說明。",
  },
  legalPages: {
    privacyEyebrow: "私隱",
    privacyTitle: "私隱政策",
    agreementEyebrow: "協議",
    agreementTitle: "用戶協議",
  },
};

const JP: SiteMessages = {
  meta: {
    title: "Flowcy Desktop — ネイティブ AI コーディングエージェント環境",
    description:
      "Claude Code、Codex、Antigravity、Cursor、OpenCode、ローカル MLX モデルをひとつのネイティブアプリで。Mac、モバイル、リモート Linux ランタイムに対応。",
    ogDescription:
      "Mac・リモート Linux ランタイム・モバイル · Claude Code、Codex、ACP",
    releaseTitle: "Flowcy Desktop — リリースノート",
    releaseDescription:
      "Flowcy Desktop macOS 版の最新機能、改善、修正情報。",
    privacyTitle: "Flowcy Desktop — プライバシーポリシー",
    privacyDescription:
      "Flowcy Desktop におけるローカルデータ、リモート Linux ランタイム、モバイル同期の取り扱い。",
    agreementTitle: "Flowcy Desktop — 利用規約",
    agreementDescription:
      "Flowcy Desktop、外部プロバイダー連携、同期サービスの利用規約。",
  },
  nav: {
    workspace: "ワークスペース",
    why: "選ばれる理由",
    remoteLinux: "リモート Linux",
    capabilities: "主な機能",
    workflow: "使い方",
    scenarios: "活用例",
    faq: "FAQ",
    releases: "リリース",
    download: "ダウンロード",
    languageLabel: "言語",
    openMenu: "メニューを開く",
    closeMenu: "メニューを閉じる",
    homeAria: "Flowcy Desktop ホーム",
    githubAria: "Flowcy Desktop の GitHub",
  },
  hero: {
    releaseSuffix: "公開中",
    platforms: "macOS 26+ · iOS · Android · Linux",
    brandLine: "Flowcy Desktop、",
    titleLine2: "ネイティブ開発",
    titleUnderline: "エージェント環境",
    description:
      "Claude Code、Codex、Antigravity、OpenCode、ローカルモデルをひとつのアプリで統合。リモート Linux ランタイムで Mac を閉じたまま開発を続けられます。",
    downloadCta: "macOS 版をダウンロード",
    remoteCta: "リモート Linux ランタイム",
    dmgMetaPrefix: "無料・オープンソース",
    dmgMetaSuffix: "Apple Silicon DMG",
    agentsActive: "3 エージェント稼働中",
    macTitle: "Mac アプリ",
    macSub: "ネイティブ SwiftUI",
    linuxTitle: "Linux 24/7",
    linuxSub: "Mac を閉じたまま",
    mobileTitle: "iOS & Android",
    mobileSub: "E2E 暗号化同期",
    screenshotAlt: "Flowcy Desktop の macOS ネイティブワークスペース",
  },
  workspace: {
    title: "構想を描く。実装はエージェントへ。",
    views: [
      {
        id: "board",
        label: "スプリントボード",
        file: "board",
        caption: "カードをドラッグするだけで独立した Git Worktree で起動。",
      },
      {
        id: "workspace",
        label: "エージェントチャット",
        file: "workspace",
        caption: "Claude Code、Codex、ACP、ローカルモデルを並べて操作。",
      },
      {
        id: "task-details",
        label: "タスク詳細",
        file: "task-details",
        caption: "計画・スレッド・差分・レビュー結果を 1 枚に集約。",
      },
      {
        id: "briefing",
        label: "ブランチブリーフィング",
        file: "briefing",
        caption: "出荷前の変更内容をわかりやすい要約として自動生成。",
      },
      {
        id: "schedules",
        label: "スケジュール",
        file: "schedules",
        caption: "離席中も定期プロンプトとフックを自動実行。",
      },
    ],
  },
  statement: {
    text: "多くのツールはエージェントを 1 つのエディタタブに閉じ込めます。Flowcy Desktop は Mac、モバイル、そして蓋を閉じても動き続けるリモート Linux ランタイムをひとつのネイティブ環境に統合します。",
  },
  remoteLinux: {
    badge: "リモート Linux ランタイム",
    title: "Mac を閉じても、リモートで開発続行。",
    lead: "Ubuntu や Debian サーバーでヘッドレス Linux ランタイムを常駐。エージェント、Docker サンドボックス、定期実行が 24 時間稼働します。",
    guideCta: "Linux ランタイムガイド",
    chapters: [
      {
        id: "lid-closed",
        title: "Mac を閉じても止まらない",
        body: "systemd ユーザー常駐により Claude Code、Codex、OpenCode、Gemini CLI、Antigravity が再起動後も稼働。スマホからいつでも指示・承認できます。",
      },
      {
        id: "ssh-pair",
        title: "ワンクリック SSH 構築と QR ペアリング",
        body: "Mac から SSH で自動構築、またはターミナルで 3 コマンド実行。6 桁認証と E2E 暗号化リレーで即座に接続します。",
      },
      {
        id: "docker-sandbox",
        title: "ジョブごとの Docker コンテナ隔離",
        body: "すべての実行は非特権コンテナ内で対象リポジトリのみマウント。ホストの SSH 鍵や Docker ソケットは隔離されます。",
      },
      {
        id: "terminals-recovery",
        title: "ライブ端末・定期実行・自動復旧",
        body: "エージェント端末の閲覧やモバイルからの安全なパスワード・OAuth 承認に対応。サーバー再起動後も文脈を保って再開します。",
      },
    ],
    visuals: {
      headlessBadge: "24/7 ヘッドレス",
      macStatus: "スリープ中",
      macSub: "バッグの中で閉じた状態",
      linuxStatus: "オンライン",
      linuxTitle: "Linux ランタイム",
      linuxSub: "Codex と Claude が稼働中",
      mobileSub: "E2E 暗号化で直接チャット",
      liveSessionLabel: "ライブセッション · orbit-api",
      liveSessionBody:
        "Webhook のリトライ処理を修正し 14 件のテストを追加しました。npm test 実行と fix/retry-backoff の push を待機中です。",
      waitingApproval: "iPhone での承認待ち",
      inspectDiff: "差分を確認",
      approvePush: "承認して Push",
      pairHeader: "60 秒でインストール＆ペアリング",
      pairLine1: "systemd 常駐を有効化済み（ログアウト後も継続）",
      pairScan: "Flowcy Desktop で QR を読み取るかリンクを貼り付け",
      pairCode: "認証コード:",
      sshCardTitle: "SSH からワンクリック構築",
      sshCardBody:
        "Mac でホストを指定するだけで Node・Python・Go・Docker を確認し、導入からペアリングまで完了。",
      permsCardTitle: "きめ細かなデバイス権限",
      permsCardBody:
        "プロジェクト・実行・承認・保守の権限をデバイスごとに管理。",
      dockerHeader: "ジョブ隔離 · Docker サンドボックス",
      dockerBadge: "デフォルト有効",
      dockerEphemeral: "非特権・使い捨て",
      dockerRows: [
        ["プロジェクト領域", "リポジトリパスのみ読み書きマウント"],
        ["エージェント CLI", "読み取り専用・アカウント別管理"],
        ["パッケージキャッシュ", "プロジェクト単位で永続化"],
        ["ホスト鍵・Docker", "コンテナ外で完全遮断"],
      ],
      dockerGuarantee:
        "フェイルクローズ設計：Docker 停止時に非隔離モードへ自動フォールバックしません。",
      terminalHeader: "ライブ端末・定期実行・復旧",
      terminalBadge: "公式ランジャーナル",
      terminalTitle: "対話型エージェント端末",
      terminalNote: "パスワードは端末へ直接送信され、エージェントには渡りません。",
      scheduleTitle: "夜間スケジュール",
      schedules: [
        "02:00 — 依存関係監査",
        "07:30 — ブランチブリーフィング",
        "再起動時 — セッション自動再開",
      ],
      recoveryNote: "処理中に再起動しても、次のメッセージで文脈を保ったまま再開できます。",
      recoveredBadge: "復旧済み",
    },
  },
  capabilities: {
    title: "コーディングエージェントに必要なすべて",
    lead: "スプリントボード、モデル自動ルーティング、E2E モバイル同期、Apple Silicon ローカルモデル、Git ガードレールをひとつに。",
    cards: [
      {
        name: "スプリントボード",
        color: "#ffda48",
        task: "計画して並列実行",
        body: "進行中へ動かすだけで独立した Git Worktree で起動し、レビュー前に自動検証を行います。",
      },
      {
        name: "エージェントルーティング",
        color: "#9cc6ff",
        task: "タスクごとに最適モデル",
        body: "Claude Code、Codex、Antigravity、Cursor、OpenCode、Gemini CLI、ローカルモデルを自在に併用。",
      },
      {
        name: "モバイル連携",
        color: "#b4f36b",
        task: "ポケットから即承認",
        body: "iOS・Android アプリから E2E 暗号化で Mac や Linux に接続。承認、差分確認、音声通話に対応。",
      },
      {
        name: "ローカル AI スタジオ",
        color: "#ffa48f",
        task: "完全オフラインの MLX / GGUF",
        body: "Apple Silicon 上で MLX Swift や llama.cpp により Hugging Face モデルを実行。画像・動画・音声スタジオも内蔵。",
      },
      {
        name: "フック＆ブリーフィング",
        color: "#cdbcff",
        task: "すべてのコミットにガードレール",
        body: "コミット前チェック、Flowcy Lint、定期実行を備え、マージ前にブランチ要約を自動生成。",
      },
    ],
    openCard: {
      name: "オープン＆拡張可能",
      task: "MCP・スキル・拡張機能",
      body: "任意の MCP サーバー接続、マーケットプレイスのスキル導入、ネイティブ拡張の開発に対応。",
      cta: "GitHub で見る",
      toolsLabel: "連携ツール",
      tools: [
        "内蔵ブラウザ＆ライブプレビュー",
        "Docker & Kubernetes",
        "GitHub & CI ステータス",
        "カスタム MCP & スキル",
      ],
    },
    stepsTitle: "アイデアから PR マージまで",
    steps: [
      {
        color: "#ffda48",
        title: "1. ストーリーを計画",
        body: "メモからタスクを構造化し、依存関係と担当エージェントを設定します。",
        file: "board",
        alt: "Flowcy Desktop のスプリントボード",
      },
      {
        color: "#b4f36b",
        title: "2. Mac または Linux で実行",
        body: "Mac の Git Worktree で並列実行、またはリモート Linux の Docker サンドボックスで常時稼働。",
        file: "workspace",
        alt: "Flowcy Desktop のエージェントチャット",
      },
      {
        color: "#ffa48f",
        title: "3. どこからでもレビュー＆出荷",
        body: "ブリーフィングと差分を確認し、スマホから承認してそのまま PR を作成。",
        file: "briefing",
        alt: "Flowcy Desktop のブランチブリーフィング",
      },
    ],
  },
  scenarios: {
    title: "ひとつの環境で、あらゆる開発フローへ",
    lead: "Mac、モバイル、ヘッドレス Linux ランタイムを横断してエージェントを協調させます。",
    examples: [
      {
        label: "Mac 閉じたまま · Linux",
        badge: "リモート Linux · Ubuntu ARM64",
        ask: "移動中に Linux サーバーで不安定な Stripe Webhook テストを直して PR を作って。",
        plan: [
          ["隔離 Docker コンテナにリポジトリをマウント", "Linux ランタイム"],
          ["べき等性の競合バグを修正", "Codex"],
          ["iPhone で承認後にテスト実行＆Push", "Claude Code"],
        ],
        result:
          "2 ファイルを修正し node:22-bookworm 上で 64 件すべて成功。MacBook を開かずに PR #418 を作成しました。",
      },
      {
        label: "並列スプリント",
        badge: "Mac · 3 Git Worktrees",
        ask: "v2.0 を UI 刷新・移行テスト・リリースノートに分割して並列実行して。",
        plan: [
          ["main から 3 つの Worktree を作成", "Flowcy Desktop"],
          ["ランディングページとテストを実装", "Antigravity"],
          ["ビルド検証とブリーフィング公開", "自動レビュー"],
        ],
        result:
          "3 ブランチすべて競合なしで検証完了。ブリーフィングと差分一覧をピン留めしました。",
      },
      {
        label: "オフライン ローカル AI",
        badge: "Apple Silicon · MLX Swift",
        ask: "社外秘の会計モジュールを完全オフラインで SQL インジェクション監査して。",
        plan: [
          ["Qwen3-Coder-MLX をローカル起動", "Flowcy Agent"],
          ["クエリ生成とバインドを検査", "ローカルエージェント"],
          ["修正パッチ適用とローカル検証", "Flowcy Lint"],
        ],
        result:
          "reports.ts の未バインド条件を 1 件修正してテスト通過。外部送信は 0 バイトです。",
      },
    ],
    faqTitle: "よくある質問",
    faqs: [
      [
        "本当に Mac を閉じたままリモート開発できますか？",
        "はい。Ubuntu や Debian（ARM64/x86_64）にヘッドレス Linux ランタイムを導入すると systemd 常駐で 24 時間稼働し、スマホや Mac から E2E 暗号化で直接接続できます。",
      ],
      [
        "対応している AI コーディングエージェントは？",
        "Claude Code、Codex、Antigravity、Cursor、OpenCode、Gemini CLI、GitHub Copilot、Qwen Code、Kimi CLI、ACP クライアント、ローカル MLX/GGUF モデルに対応します。",
      ],
      [
        "Docker によるジョブ隔離の仕組みは？",
        "各リモート実行は使い捨ての非特権 Docker コンテナ内で対象リポジトリのみマウントされ、ホスト鍵や Docker ソケットにはアクセスできません。",
      ],
      [
        "モバイル同期はエンドツーエンド暗号化されていますか？",
        "はい。6 桁コードでデバイスを相互検証し、LAN またはリレー経由で暗号文のみをやり取りします。",
      ],
      [
        "Flowcy Desktop は無料・オープンソースですか？",
        "はい。GitHub で無料公開されています。お持ちのエージェント契約やオフラインのローカルモデルをそのまま利用できます。",
      ],
    ],
    ctaBadge: "macOS 26+ · iOS · Android · Linux ランタイム",
    ctaTitle: "エージェントに、専用の仕事場を。",
    ctaBody:
      "Flowcy Desktop を導入し、スマホとリモート Linux ランタイムを数分で連携しましょう。",
    ctaDownload: "macOS 版をダウンロード",
    ctaGithub: "GitHub で Star",
  },
  footer: {
    releaseNotes: "リリースノート",
    privacy: "プライバシー",
    userAgreement: "利用規約",
    support: "サポート",
    copyrightSuffix: "Flowcy Desktop. Built for speed.",
  },
  releasePage: {
    eyebrow: "変更履歴",
    title: "Flowcy Desktop の最新アップデート",
    lead: "Flowcy Desktop macOS 版の新機能、改善点、修正一覧。",
    downloadPrefix: "ダウンロード",
    latestLabel: "最新版",
    allReleases: "GitHub ですべて見る",
    unavailableTitle: "リリースノートを取得できませんでした",
    unavailableBody:
      "現在 GitHub に接続できません。最新ビルドの直接ダウンロードは引き続き利用できます。",
    downloadLatest: "最新ビルドをダウンロード",
    versionsLabel: "バージョン",
    prereleaseBadge: "プレリリース",
    buildPrefix: "ビルド",
    download: "ダウンロード",
    viewOnGithub: "GitHub で見る",
    noNotes: "このビルドのリリースノートはありません。",
  },
  legalPages: {
    privacyEyebrow: "プライバシー",
    privacyTitle: "プライバシーポリシー",
    agreementEyebrow: "利用規約",
    agreementTitle: "利用規約",
  },
};

export const MESSAGES: Record<Locale, SiteMessages> = {
  en: EN,
  "zh-CN": ZH_CN,
  "zh-HK": ZH_HK,
  jp: JP,
};

export function getMessages(locale: Locale): SiteMessages {
  return MESSAGES[locale];
}
