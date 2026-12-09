const { execFileSync } = require('node:child_process');
module.exports = async function sign(config) {
  const { QA_PYTHON, QA_TSA_SCRIPT, QA_OPENSSL, QA_TS_AREA } = process.env;
  execFileSync(QA_PYTHON, [QA_TSA_SCRIPT, QA_OPENSSL, QA_TS_AREA, config.path], {stdio:'inherit'});
};
