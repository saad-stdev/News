@echo off
rem NewsDesk BD launcher. Uses Node.js from PATH, or the portable runtime installed for FundScope (F:\MF\.runtime\node).
cd /d "%~dp0"
where node >nul 2>nul || set "PATH=F:\MF\.runtime\node;%PATH%"
if not exist node_modules ( call npm install --no-fund --no-audit )
rem Optional: enable AI grouping across Bangla/English + summaries
rem set ANTHROPIC_API_KEY=your-key
start "" http://localhost:4280
node server\index.js
