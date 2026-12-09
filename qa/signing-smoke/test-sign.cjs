const { execFileSync } = require('node:child_process');
const fs=require('node:fs');
const path=require('node:path');
module.exports = async function sign(config) {
  const { QA_PYTHON, QA_TSA_SCRIPT, QA_OPENSSL, QA_TS_AREA, RUNNER_TEMP } = process.env;
  execFileSync(QA_PYTHON, [QA_TSA_SCRIPT, QA_OPENSSL, QA_TS_AREA, config.path], {stdio:'inherit'});
  fs.appendFileSync(path.join(RUNNER_TEMP,'qa-nsis-hook.jsonl'),JSON.stringify({path:config.path,name:path.basename(config.path),hash:config.hash})+'\n');
};
