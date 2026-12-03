#!/bin/bash
# Creates the scratch repositories the smoke matrix uses, all under $1 (which must not exist yet):
#   conf/         a Swift repo with branches left and right that both change Cart.total, and both add describe()
#   inter/        a Swift repo with topic-v1 and topic-v2, two iterations of one change on main
#   clone-stage/  a clone of $2 with a staged edit, an unstaged edit and an untracked file
#   clone-stack/  a clean clone of $2 for running a stack script
set -euo pipefail
out=$1
source_repo=$2
[[ ! -e $out ]] || { echo "$out exists" >&2; exit 2; }
mkdir -p "$out"
export GIT_AUTHOR_NAME=smoke GIT_AUTHOR_EMAIL=smoke@example.invalid
export GIT_COMMITTER_NAME=smoke GIT_COMMITTER_EMAIL=smoke@example.invalid
export GIT_CONFIG_NOSYSTEM=1 HOME="$out"

cart_base() {
cat <<'EOF'
struct Cart {
    var items: [Int] = []
    var discount = 0

    func total(limit: Int) -> Int {
        var sum = 0
        for item in items {
            if item > limit {
                continue
            }
            sum += item
        }
        let final = sum - discount
        return final
    }

    func count() -> Int {
        return items.count
    }
}
EOF
}

# conf: left changes the condition, right changes the accumulation and the result; both add describe().
repo=$out/conf
git init -q -b main "$repo"
mkdir -p "$repo/Sources/App"
cart_base > "$repo/Sources/App/Cart.swift"
git -C "$repo" add -A
git -C "$repo" commit -q -m base
git -C "$repo" switch -q -c left
sed -i '' 's/if item > limit {/if item >= limit {/' "$repo/Sources/App/Cart.swift"
cat >> "$repo/Sources/App/Cart.swift" <<'EOF'

extension Cart {
    func describe() -> String {
        return "cart of \(items.count)"
    }
}
EOF
git -C "$repo" commit -q -am "left: skip items at the limit"
git -C "$repo" switch -q main
git -C "$repo" switch -q -c right
sed -i '' 's/sum += item$/sum += item * 2/' "$repo/Sources/App/Cart.swift"
sed -i '' 's/let final = sum - discount/let final = max(0, sum - discount)/' "$repo/Sources/App/Cart.swift"
cat >> "$repo/Sources/App/Cart.swift" <<'EOF'

extension Cart {
    func describe() -> String {
        return "\(items.count) items"
    }
}
EOF
git -C "$repo" commit -q -am "right: double items and clamp the total"
git -C "$repo" switch -q main

# inter: two iterations of one topic. v1 changes the condition; v2 changes it differently and also count().
repo=$out/inter
git init -q -b main "$repo"
mkdir -p "$repo/Sources/App"
cart_base > "$repo/Sources/App/Cart.swift"
git -C "$repo" add -A
git -C "$repo" commit -q -m base
git -C "$repo" switch -q -c topic-v1
sed -i '' 's/if item > limit {/if item >= limit {/' "$repo/Sources/App/Cart.swift"
git -C "$repo" commit -q -am "topic v1"
git -C "$repo" switch -q main
git -C "$repo" switch -q -c topic-v2
sed -i '' 's/if item > limit {/if item > limit || item < 0 {/' "$repo/Sources/App/Cart.swift"
sed -i '' 's/return items.count/return items.filter { $0 > 0 }.count/' "$repo/Sources/App/Cart.swift"
git -C "$repo" commit -q -am "topic v2"
git -C "$repo" switch -q main

# clone-stage: staged, unstaged and untracked changes on top of HEAD.
repo=$out/clone-stage
git clone -q --no-hardlinks "$source_repo" "$repo"
file=$repo/Sources/FlowDeltaCore/FlowDeltaVersion.swift
cat >> "$file" <<'EOF'

extension FlowDeltaVersion {
    static func smokeLabel(_ prefix: String) -> String {
        return prefix + current
    }
}
EOF
git -C "$repo" add Sources/FlowDeltaCore/FlowDeltaVersion.swift
sed -i '' 's/return prefix + current/if prefix.isEmpty { return current }\
        return prefix + " " + current/' "$file"
cat > "$repo/Sources/FlowDeltaCore/SmokeUntracked.swift" <<'EOF'
enum SmokeUntracked {
    static func double(_ value: Int) -> Int {
        return value * 2
    }
}
EOF

# clone-stack: a clean clone checked out at the stack's target.
repo=$out/clone-stack
git clone -q --no-hardlinks "$source_repo" "$repo"
echo "scratch ready in $out"
