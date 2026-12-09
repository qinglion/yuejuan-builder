const { execFileSync } = require('node:child_process');
module.exports = async function verifySigner(config) {
  execFileSync(process.env.QA_SIGNTOOL, ['sign','/fd','SHA256','/sha1',process.env.QA_THUMB,'/tr',process.env.QA_TSA,'/td','SHA256',config.path], {stdio:'inherit'});
};
