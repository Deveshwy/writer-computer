#!/bin/zsh
# Dev build for screenshots and tests.
set -e
export PATH=$HOME/.blood/bin:$PATH
cd ${0:A:h}
mkdir -p ../../../bench/build
blood build writer.main -o ../../../bench/build/writer ${1:---dev} 2>&1 | grep -v "^  hint"
