// fixer_rules.js [repo] - prints FIXER_RULES of workflows/orchestration.js, evaluated on its own (exit 1 when it is missing).
// The constant is a run of single-quoted literals ending at the first blank line, so it can be cut out and evaluated alone;
// scenarios_neutral.js checks every fixer prompt carries it.
const fs = require('fs')
const path = require('path')

function extractFixerRules(src) {
  const start = src.indexOf('const FIXER_RULES =')
  if (start < 0) return null
  const end = src.indexOf('\n\n', start)          // the definition ends at the first blank line
  const block = src.slice(start, end < 0 ? undefined : end)
  try { return new Function(block + '\nreturn FIXER_RULES')() } catch (e) { return null }
}

module.exports = { extractFixerRules }

if (require.main === module) {
  const repo = process.argv[2] || path.resolve(__dirname, '..', '..')
  const text = extractFixerRules(fs.readFileSync(path.join(repo, 'workflows', 'orchestration.js'), 'utf8'))
  if (typeof text !== 'string' || !text) process.exit(1)
  process.stdout.write(text)
}
