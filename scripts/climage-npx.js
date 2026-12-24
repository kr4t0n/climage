#!/usr/bin/env node
// The image's `npx`, installed as /usr/local/bin/climage-npx.
//
// npx looks for an installed command in the project and under
// NPM_CONFIG_PREFIX, never in /usr/local, so stock `npx skills` downloads the
// newest release past the image's pin. This runs the pin for a plain
// `npx [-y] skills …` and hands every other command line to npm's npx.
// See AGENTS.md.
'use strict';

const fs = require('node:fs');
const path = require('node:path');

const NPM_NPX = '/usr/local/lib/node_modules/npm/bin/npx-cli.js';
const PINNED_SKILLS = '/usr/local/bin/skills';

// Any other option may name a package, a directory or a value of its own, so
// it leaves the command line to npm.
const PLAIN_OPTIONS = new Set(['-y', '--yes', '--no', '--no-install']);

function isFile(file) {
  try {
    return fs.statSync(file).isFile();
  } catch {
    return false;
  }
}

function packageProvidesSkills(dir) {
  try {
    const pkg = JSON.parse(fs.readFileSync(path.join(dir, 'package.json'), 'utf8'));
    return path.basename(pkg.name ?? '') === 'skills' || Boolean(pkg.bin?.skills);
  } catch {
    return false;
  }
}

// npm prefers a project's own `skills`, then one under the global prefix.
function installedElsewhere() {
  for (let dir = process.cwd(); ; dir = path.dirname(dir)) {
    if (isFile(path.join(dir, 'node_modules/.bin/skills')) || packageProvidesSkills(dir)) {
      return true;
    }
    if (dir === path.dirname(dir)) break;
  }
  const prefix = process.env.NPM_CONFIG_PREFIX ?? process.env.npm_config_prefix;
  return !prefix || isFile(path.join(prefix, 'bin/skills'));
}

const args = process.argv.slice(2);
let command = args.findIndex((arg) => !PLAIN_OPTIONS.has(arg));
if (args[command] === '--') {
  command += 1;
} else if (args[command - 1] === '--no') {
  // npx reads a bare word right after --no as that option's value.
  command = -1;
}

if (args[command] === 'skills' && isFile(PINNED_SKILLS) && !installedElsewhere()) {
  process.argv = [process.argv[0], PINNED_SKILLS, ...args.slice(command + 1)];
} else {
  process.argv[1] = NPM_NPX;
}
// import() loads both npm's CommonJS file and the ES module `skills` ships.
import(process.argv[1]);
