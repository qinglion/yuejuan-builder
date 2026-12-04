import {createElectronBuilderConfig} from './scripts/electron-builder-config.mjs'
const config = createElectronBuilderConfig(process.env, 'win32', 'x64')
export const prepare = config.beforeBuild
config.directories.output = process.env.QC_DIAG_OUTPUT
config.extraMetadata.version = '0.2.3-alpha.2.5'
config.artifactName = 'candidate.exe'
delete config.beforeBuild
delete config.afterPack
delete config.afterSign
delete config.artifactBuildCompleted
export default config
