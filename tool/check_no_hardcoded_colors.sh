#!/bin/sh
# 规格 FR-10：界面代码不能写死颜色，只能用皮肤的语义颜色（context.omni）。
# 只有 lib/ui/theme/ 和 lib/core/skins/ 允许出现颜色字面量。
set -eu
cd "$(dirname "$0")/.."

hits=$(grep -rnE '(^|[^A-Za-z_])(Color\(0x|Color\.fromA?RGBO?\(|Colors\.[a-z])' lib \
  --include='*.dart' \
  | grep -v '^lib/ui/theme/' \
  | grep -v '^lib/core/skins/' || true)

if [ -n "$hits" ]; then
  echo "发现写死的颜色，请改用 context.omni 里的语义颜色：" >&2
  echo "$hits" >&2
  exit 1
fi
echo "颜色检查通过"
