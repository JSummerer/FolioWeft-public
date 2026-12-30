#!/bin/zsh -f
# A separate example so the existing 50,000-file demo can stay open.
exec "${0:A:h}/open-example.sh" --graph-3d cloud
