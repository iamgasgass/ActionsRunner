# Prove veloci dell'esecutore sul Mac, senza aspettare tutta la build.
set -o pipefail
swift test --package-path Packages/OnDeviceKit --filter "${PROVE:-MacroHostTests|ProgramRunnerTests|OnDeviceRunTests}" 2>&1 | grep -vE "^\[[0-9]+/" | tail -300
