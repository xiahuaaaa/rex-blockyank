-- Synthetic terminal RPC fixtures (process, program_resume_records, program_status)
-- mirroring Rex server payloads using neutral demo paths and synthetic UUIDs.

local M = {}

M.HOME = "/home/alice"

M.blocks = {
  -- agy WITH OSC 7577 and cwd mismatch (fg.cwd=/home/alice, resume.cwd=/home/alice/.config/demo-app)
  ["block:00000000-0000-4000-8000-000000000001"] = {
    process = {
      foreground = {
        pid = 65907,
        name = "agy",
        argv0 = "agy",
        cwd = "/home/alice",
      },
      home = M.HOME,
    },
    program_resume_records = {
      records = {
        {
          owner = { pid = 65907, name = "agy" },
          program = "agy",
          rule = "agy",
          cwd = "/home/alice/.config/demo-app",
          chosen = true,
          trusted = true,
          command = { "agy", "--conversation", "11111111-1111-4111-8111-111111111111" },
        },
      },
    },
    program_status = {
      records = {
        {
          state = "working",
          app = "antigravity",
          effective_app = "antigravity",
          owner = { pid = 65907, name = "agy" },
        },
      },
    },
  },

  -- Remote-host pane running agy (tests local_host_id remote detection -> server icon, skip local ps/lsof)
  ["block:00000000-0000-4000-8000-000000000002"] = {
    process = {
      foreground = {
        pid = 70001,
        name = "zsh",
        argv0 = "zsh",
        cwd = "/srv/remote-app",
      },
      home = "/home/remote",
    },
    program_resume_records = { records = {} },
    program_status = { records = {} },
  },

  -- agy WITHOUT OSC 7577 (fallback to lsof presence / ps)
  ["block:00000000-0000-4000-8000-000000000009"] = {
    process = {
      foreground = {
        pid = 96286,
        name = "agy",
        argv0 = "agy",
        cwd = "/home/alice/dev/demo-api",
      },
      home = M.HOME,
    },
    program_resume_records = { records = {} },
    program_status = {
      records = {
        {
          state = "idle",
          app = "antigravity",
          effective_app = "antigravity",
          owner = { pid = 96286, name = "agy" },
        },
      },
    },
  },

  -- claude WITH OSC 7577 (cwd contains `.` and lowercase `/volumes/` APFS mismatch)
  ["block:00000000-0000-4000-8000-000000000010"] = {
    process = {
      foreground = {
        pid = 95840,
        name = "claude",
        argv0 = "claude",
        cwd = "/volumes/Data/v1.2/demo-app",
      },
      home = M.HOME,
    },
    program_resume_records = {
      records = {
        {
          owner = { pid = 95840, name = "claude" },
          program = "claude",
          rule = "claude",
          cwd = "/volumes/Data/v1.2/demo-app",
          chosen = true,
          trusted = true,
          command = { "claude", "--resume", "66666666-6666-4666-8666-666666666666" },
        },
      },
    },
    program_status = {
      records = {
        {
          state = "idle",
          app = "claude-code",
          effective_app = "claude-code",
          owner = { pid = 95840, name = "claude" },
        },
      },
    },
  },

  -- Plain fish WITH STALE program_status (owner.pid 95893 ~= foreground.pid 95621)
  ["block:00000000-0000-4000-8000-000000000011"] = {
    process = {
      foreground = {
        pid = 95621,
        name = "fish",
        argv0 = "-fish",
        cwd = "/home/alice/dev/demo-web",
      },
      home = M.HOME,
    },
    program_resume_records = {
      records = {
        -- Stale resume record owned by exited PID 95893
        {
          owner = { pid = 95893, name = "agy" },
          program = "agy",
          rule = "agy",
          cwd = "/home/alice/dev/demo-web",
          chosen = true,
          trusted = true,
          command = { "agy", "--conversation", "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa" },
        },
      },
    },
    program_status = {
      records = {
        {
          state = "idle",
          app = "antigravity",
          effective_app = "antigravity",
          owner = { pid = 95893, name = "agy" },
        },
      },
    },
  },

  -- Plain fish (zoomed tab pane #1)
  ["block:00000000-0000-4000-8000-000000000006"] = {
    process = {
      foreground = {
        pid = 95565,
        name = "fish",
        argv0 = "-fish",
        cwd = "/Volumes/Data/bench-suite",
      },
      home = M.HOME,
    },
    program_resume_records = { records = {} },
    program_status = { records = {} },
  },

  -- agy WITH OSC 7577 on `logs && alerts`
  ["block:00000000-0000-4000-8000-000000000008"] = {
    process = {
      foreground = {
        pid = 96261,
        name = "agy",
        argv0 = "agy",
        cwd = "/Volumes/Data/ops/service-a",
      },
      home = M.HOME,
    },
    program_resume_records = {
      records = {
        {
          owner = { pid = 96261, name = "agy" },
          program = "agy",
          rule = "agy",
          cwd = "/Volumes/Data/ops/service-a",
          chosen = true,
          trusted = true,
          command = { "agy", "--conversation", "55555555-5555-4555-8555-555555555555" },
        },
      },
    },
    program_status = { records = {} },
  },
}

return M
