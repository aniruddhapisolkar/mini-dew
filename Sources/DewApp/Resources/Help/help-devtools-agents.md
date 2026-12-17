# Chrome DevTools MCP and Playwright with Dew
keywords: chrome devtools mcp devtools-mcp chrome-devtools-mcp cdp puppeteer playwright browser-use stagehand connect claude codex coding agent debug

Yes: Chrome DevTools MCP works with Dew, as do Playwright, Puppeteer and browser-use. Turn on [[setting:command-line]] and connect the agent (Claude Code, Codex, Cursor) in Settings › AI › Agents, or with `dew connect`. Then give it the address from `dew cdp`, which sees only the agent's pages. For Claude Code: `claude mcp add chrome-devtools -- sh -c 'exec npx -y chrome-devtools-mcp@latest --wsEndpoint "$(dew cdp)"'`. Dew asks each time the agent starts: if the server didn't start, answer, then reconnect it (/mcp).
