-- Synthetic Rex session.list & session.view fixtures for offline regression tests.
-- Mirrors the authoritative Rex session.view schema, covering:
--   * multi-pane nested splits (horizontal + vertical)
--   * floating & minimized layers
--   * zoomed tabs, active windows, focused blocks
--   * non-terminal creators (fs, onboarding, tunnel)
--   * unnamed windows, CJK labels (`服务端`, `多模块并行构建`), `logs && alerts`, spaces in session label

local M = {}

M.LOCAL_HOST_ID = "host-local-1111"
M.REMOTE_HOST_ID = "host-remote-9999"

M.sessions = {
  { session_id = "session:10000000-0000-4000-8000-000000000001", label = "dev" },
  { session_id = "session:10000000-0000-4000-8000-000000000002", label = "ops" },
  { session_id = "session:10000000-0000-4000-8000-000000000003", label = "work" },
  { session_id = "session:10000000-0000-4000-8000-000000000004", label = "side project" },
}

M.views = {
  -- Session 1: dev (nested splits + unnamed window + non-terminal blocks + floating & minimized + remote block)
  ["session:10000000-0000-4000-8000-000000000001"] = {
    revision = 1001,
    session_id = "session:10000000-0000-4000-8000-000000000001",
    label = "dev",
    active_window_id = "window:20000000-0000-4000-8000-000000000101",
    windows = {
      {
        window_id = "window:20000000-0000-4000-8000-000000000101",
        label = "docs & notes",
        focused_block_id = "block:00000000-0000-4000-8000-000000000001",
        layers = {
          {
            layer_id = "layer:tiled-1",
            kind = "tiled",
            bounds = { 0, 0, 1, 1 },
            layout = {
              rect = { 0, 0, 1, 1 },
              split = {
                split_id = "split:root-1",
                direction = "horizontal",
                ratio = 0.5,
                before = {
                  rect = { 0, 0, 0.5, 1 },
                  block_id = "block:00000000-0000-4000-8000-000000000001",
                },
                after = {
                  rect = { 0.5, 0, 0.5, 1 },
                  split = {
                    split_id = "split:nested-1",
                    direction = "vertical",
                    ratio = 0.5,
                    before = {
                      rect = { 0.5, 0, 0.5, 0.5 },
                      block_id = "block:00000000-0000-4000-8000-000000000091",
                    },
                    after = {
                      rect = { 0.5, 0.5, 0.5, 0.5 },
                      block_id = "block:00000000-0000-4000-8000-000000000002",
                    },
                  },
                },
              },
            },
            -- Intentionally out of layout order to verify layout-tree ordering is honored
            blocks = {
              {
                block_id = "block:00000000-0000-4000-8000-000000000002",
                label = "shell",
                creator_name = "com.superlogical.terminal",
                flavor = "com.superlogical.terminal.shell",
                host_id = M.REMOTE_HOST_ID,
              },
              {
                block_id = "block:00000000-0000-4000-8000-000000000091",
                label = "files",
                creator_name = "com.superlogical.fs",
                flavor = "com.superlogical.fs.fs",
                host_id = M.LOCAL_HOST_ID,
              },
              {
                block_id = "block:00000000-0000-4000-8000-000000000001",
                label = "shell",
                creator_name = "com.superlogical.terminal",
                flavor = "com.superlogical.terminal.shell",
                host_id = M.LOCAL_HOST_ID,
              },
            },
          },
          {
            layer_id = "layer:float-1",
            kind = "floating",
            bounds = { 0.2, 0.2, 0.6, 0.6 },
            layout = {
              rect = { 0, 0, 1, 1 },
              block_id = "block:00000000-0000-4000-8000-000000000003",
            },
            blocks = {
              {
                block_id = "block:00000000-0000-4000-8000-000000000003",
                label = "shell",
                creator_name = "com.superlogical.terminal",
                flavor = "com.superlogical.terminal.shell",
                host_id = M.LOCAL_HOST_ID,
              },
            },
          },
          {
            layer_id = "layer:float-min-1",
            kind = "floating",
            state = "minimized",
            bounds = { 0.1, 0.1, 0.4, 0.4 },
            layout = {
              rect = { 0, 0, 1, 1 },
              block_id = "block:00000000-0000-4000-8000-000000000004",
            },
            blocks = {
              {
                block_id = "block:00000000-0000-4000-8000-000000000004",
                label = "shell",
                creator_name = "com.superlogical.terminal",
                flavor = "com.superlogical.terminal.shell",
                host_id = M.LOCAL_HOST_ID,
              },
            },
          },
          {
            layer_id = "layer:nonterm-2",
            kind = "floating",
            bounds = { 0, 0, 0.5, 0.5 },
            layout = nil,
            blocks = {
              {
                block_id = "block:00000000-0000-4000-8000-000000000092",
                label = "welcome",
                creator_name = "com.superlogical.onboarding",
                flavor = "com.superlogical.onboarding.onboarding",
                host_id = M.LOCAL_HOST_ID,
              },
              {
                block_id = "block:00000000-0000-4000-8000-000000000093",
                label = "tunnel",
                creator_name = "com.superlogical.tunnel",
                flavor = "com.superlogical.tunnel.dial",
                host_id = M.LOCAL_HOST_ID,
              },
            },
          },
        },
      },
      {
        window_id = "window:20000000-0000-4000-8000-000000aa11bb",
        label = "", -- Unnamed window falls back to short window_id suffix
        focused_block_id = "block:00000000-0000-4000-8000-000000000005",
        layers = {
          {
            layer_id = "layer:tiled-unnamed",
            kind = "tiled",
            bounds = { 0, 0, 1, 1 },
            layout = {
              rect = { 0, 0, 1, 1 },
              block_id = "block:00000000-0000-4000-8000-000000000005",
            },
            blocks = {
              {
                block_id = "block:00000000-0000-4000-8000-000000000005",
                label = "shell",
                creator_name = "com.superlogical.terminal",
                flavor = "com.superlogical.terminal.shell",
                host_id = M.LOCAL_HOST_ID,
              },
            },
          },
        },
      },
    },
  },

  -- Session 2: ops (zoomed CJK tab + active `logs && alerts` tab)
  ["session:10000000-0000-4000-8000-000000000002"] = {
    revision = 2001,
    session_id = "session:10000000-0000-4000-8000-000000000002",
    label = "ops",
    active_window_id = "window:20000000-0000-4000-8000-000000000202",
    windows = {
      {
        window_id = "window:20000000-0000-4000-8000-000000000201",
        label = "多模块并行构建",
        focused_block_id = "block:00000000-0000-4000-8000-000000000007",
        zoomed_block_id = "block:00000000-0000-4000-8000-000000000007",
        tiled_zoomed_block_id = "block:00000000-0000-4000-8000-000000000007",
        layers = {
          {
            layer_id = "layer:ops-1",
            kind = "tiled",
            bounds = { 0, 0, 1, 1 },
            layout = {
              rect = { 0, 0, 1, 1 },
              split = {
                split_id = "split:ops-1",
                direction = "horizontal",
                ratio = 0.5,
                before = {
                  rect = { 0, 0, 0.5, 1 },
                  block_id = "block:00000000-0000-4000-8000-000000000006",
                },
                after = {
                  rect = { 0.5, 0, 0.5, 1 },
                  block_id = "block:00000000-0000-4000-8000-000000000007",
                },
              },
            },
            blocks = {
              {
                block_id = "block:00000000-0000-4000-8000-000000000006",
                label = "shell",
                creator_name = "com.superlogical.terminal",
                flavor = "com.superlogical.terminal.shell",
                host_id = M.LOCAL_HOST_ID,
              },
              {
                block_id = "block:00000000-0000-4000-8000-000000000007",
                label = "shell",
                creator_name = "com.superlogical.terminal",
                flavor = "com.superlogical.terminal.shell",
                host_id = M.LOCAL_HOST_ID,
              },
            },
          },
        },
      },
      {
        window_id = "window:20000000-0000-4000-8000-000000000202",
        label = "logs && alerts",
        focused_block_id = "block:00000000-0000-4000-8000-000000000008",
        layers = {
          {
            layer_id = "layer:ops-2",
            kind = "tiled",
            bounds = { 0, 0, 1, 1 },
            layout = {
              rect = { 0, 0, 1, 1 },
              block_id = "block:00000000-0000-4000-8000-000000000008",
            },
            blocks = {
              {
                block_id = "block:00000000-0000-4000-8000-000000000008",
                label = "shell",
                creator_name = "com.superlogical.terminal",
                flavor = "com.superlogical.terminal.shell",
                host_id = M.LOCAL_HOST_ID,
              },
            },
          },
        },
      },
    },
  },

  -- Session 3: work (CJK multi-pane tab `服务端` + stale-status fish tab)
  ["session:10000000-0000-4000-8000-000000000003"] = {
    revision = 3001,
    session_id = "session:10000000-0000-4000-8000-000000000003",
    label = "work",
    active_window_id = "window:20000000-0000-4000-8000-000000000301",
    windows = {
      {
        window_id = "window:20000000-0000-4000-8000-000000000301",
        label = "服务端",
        focused_block_id = "block:00000000-0000-4000-8000-000000000010",
        layers = {
          {
            layer_id = "layer:work-1",
            kind = "tiled",
            bounds = { 0, 0, 1, 1 },
            layout = {
              rect = { 0, 0, 1, 1 },
              split = {
                split_id = "split:work-1",
                direction = "horizontal",
                ratio = 0.5,
                before = {
                  rect = { 0, 0, 0.5, 1 },
                  block_id = "block:00000000-0000-4000-8000-000000000009",
                },
                after = {
                  rect = { 0.5, 0, 0.5, 1 },
                  block_id = "block:00000000-0000-4000-8000-000000000010",
                },
              },
            },
            blocks = {
              {
                block_id = "block:00000000-0000-4000-8000-000000000009",
                label = "shell",
                creator_name = "com.superlogical.terminal",
                flavor = "com.superlogical.terminal.shell",
                host_id = M.LOCAL_HOST_ID,
              },
              {
                block_id = "block:00000000-0000-4000-8000-000000000010",
                label = "shell",
                creator_name = "com.superlogical.terminal",
                flavor = "com.superlogical.terminal.shell",
                host_id = M.LOCAL_HOST_ID,
              },
            },
          },
        },
      },
      {
        window_id = "window:20000000-0000-4000-8000-000000000302",
        label = "web ui",
        focused_block_id = "block:00000000-0000-4000-8000-000000000011",
        layers = {
          {
            layer_id = "layer:work-2",
            kind = "tiled",
            bounds = { 0, 0, 1, 1 },
            layout = {
              rect = { 0, 0, 1, 1 },
              block_id = "block:00000000-0000-4000-8000-000000000011",
            },
            blocks = {
              {
                block_id = "block:00000000-0000-4000-8000-000000000011",
                label = "shell",
                creator_name = "com.superlogical.terminal",
                flavor = "com.superlogical.terminal.shell",
                host_id = M.LOCAL_HOST_ID,
              },
            },
          },
        },
      },
    },
  },

  -- Session 4: side project (space in session label)
  ["session:10000000-0000-4000-8000-000000000004"] = {
    revision = 4001,
    session_id = "session:10000000-0000-4000-8000-000000000004",
    label = "side project",
    active_window_id = "window:20000000-0000-4000-8000-000000000401",
    windows = {
      {
        window_id = "window:20000000-0000-4000-8000-000000000401",
        label = "sandbox",
        focused_block_id = "block:00000000-0000-4000-8000-000000000012",
        layers = {
          {
            layer_id = "layer:fun-1",
            kind = "tiled",
            bounds = { 0, 0, 1, 1 },
            layout = {
              rect = { 0, 0, 1, 1 },
              block_id = "block:00000000-0000-4000-8000-000000000012",
            },
            blocks = {
              {
                block_id = "block:00000000-0000-4000-8000-000000000012",
                label = "shell",
                creator_name = "com.superlogical.terminal",
                flavor = "com.superlogical.terminal.shell",
                host_id = M.LOCAL_HOST_ID,
              },
            },
          },
        },
      },
    },
  },
}

return M
