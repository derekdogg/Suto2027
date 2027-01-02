// Where a build of Suto is looked for. No vscode dependency, so test/ can run it.
const fs = require('fs');
const path = require('path');

// The first Win64/Release/<exeName> above the script, nearest first, then in
// the workspace folders, in order; null if there is none. The script's own
// repository comes first: with two Suto checkouts in one workspace, each
// one's scripts run on its own build and its own lib.
function findInBuildFolders(scriptPath, workspaceFolders, exeName) {
  const roots = [];
  let dir = path.dirname(scriptPath);
  for (;;) {
    roots.push(dir);
    const parent = path.dirname(dir);
    if (parent === dir) break;
    dir = parent;
  }
  for (const root of roots.concat(workspaceFolders)) {
    const exe = path.join(root, 'Win64', 'Release', exeName);
    if (fs.existsSync(exe)) return exe;
  }
  return null;
}

module.exports = { findInBuildFolders };
