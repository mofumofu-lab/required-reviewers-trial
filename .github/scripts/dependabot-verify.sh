#!/usr/bin/env bash
# Dependabot の PR を確かめ、マージしてよいかを PR のコメントに書く(決定12 の「Dependabot の PR」)。
# .github/workflows/dependabot-verify.yaml から呼ぶ。
#
# 使い方
#   dependabot-verify.sh select <作業のディレクトリ> [PR の番号]
#     開いている Dependabot の PR から、今の head をまだ確かめていないものを選び、<作業のディレクトリ>/targets.json に書く。
#     今の head を確かめていない PR は、Ready なら Draft にする。ci-ok が済んでいない PR と、MAX_PRS を超えた分は選ばず、次の回に回す。
#   dependabot-verify.sh publish <作業のディレクトリ>
#     targets.json と、スキル dependabot-verify が書いた <作業のディレクトリ>/summaries/<PR の番号>.md から、コメントを書く。
#     判定が ready の PR は Ready にする。
#
# Ready にするかは、このスクリプトだけで決める。
# スキルが書く内容のまとめは、第三者の文章(PR の本文・リリースノート・ログ)を読んで書くので、判定には使わない。
#
# コメントの最後の行に、次のマーカーを置く。github-actions[bot] が書いたコメントのマーカーだけを読む。
#   <!-- dependabot-verify <判定> head=<40桁の head> -->
#   判定は ready(マージしてよい)、failed(ci-ok が落ちた)、held(lockfile の commit を照合できなかった)のどれかである。
# 今の head のマーカーがある PR は、もう確かめたものとして選ばない。
#
# 環境変数
#   GH_REPO   対象のリポジトリ(owner/name)
#   GH_TOKEN  select と publish は、contents: write と pull-requests: write が要る(Draft と Ready の切り替えのため)
set -euo pipefail

: "${GH_REPO:?GH_REPO が無い}"
# 1回に確かめる本数。Claude のジョブが上限の時間に収まるようにする。選ばなかった PR も Draft にはする。
MAX_PRS=${MAX_PRS:-6}

marker_re='<!-- dependabot-verify (ready|failed|held) head=([0-9a-f]{40}) -->'

# verified_heads は、github-actions[bot] がマーカーを書いた head を1行ずつ出す。
verified_heads() {
	gh api --paginate "repos/$GH_REPO/issues/$1/comments" \
		--jq '.[] | select(.user.login == "github-actions[bot]") | .body' |
		grep -oE "$marker_re" | sed -E 's/.* head=([0-9a-f]{40}) -->/\1/' || true
}

# lock_entries は、lockfile の dependencies の項目を「キー<TAB>ref<TAB>commit」の1行ずつで出す。
lock_entries() {
	gh api -H 'Accept: application/vnd.github.raw' \
		"repos/$GH_REPO/contents/.github/workflows/actions.lock?ref=$1" |
		awk '
			/^dependencies:/ { d = 1; next }
			/^[^ ]/ { d = 0 }
			d && /^    \047/ { k = $1; gsub(/\047|:$/, "", k) }
			d && /^        ref:/ { r = $2; gsub(/\047/, "", r) }
			d && /^        commit:/ { c = $2; gsub(/\047|sha1-/, "", c); print k "\t" r "\t" c }
		'
}

# check_lock は、head の lockfile で増えたか変わった項目を、上流のタグのコミットと照合し、JSON の配列で出す。
# 注釈付きのタグも、commits の API がコミットまで辿る。
check_lock() {
	local base=$1 head=$2 key ref commit repo actual result
	local today
	today=$(date -u +%F)
	LC_ALL=C comm -13 <(lock_entries "$base" | LC_ALL=C sort) <(lock_entries "$head" | LC_ALL=C sort) |
		while IFS=$'\t' read -r key ref commit; do
			repo=$(printf '%s' "${key%@*}" | cut -d/ -f1-2)
			if actual=$(gh api "repos/$repo/commits/$ref" --jq .sha 2>/dev/null); then
				if [ "$actual" = "$commit" ]; then result=match; else result=mismatch; fi
			else
				actual=""
				result=unverifiable
			fi
			jq -cn --arg key "$key" --arg ref "$ref" --arg commit "$commit" --arg actual "$actual" \
				--arg result "$result" --arg repo "$repo" --arg date "$today" \
				'{key: $key, ref: $ref, commit: $commit, actual: $actual, result: $result, command: "gh api repos/\($repo)/commits/\($ref)", date: $date}'
		done | jq -cs .
}

# approve は、ルールセットが Approve を求めるかと、その理由を JSON で出す。
# file_patterns は、** も * も / をまたぐものとして当てる。広く当たる分には、Approve が要る側に倒れる。
approve() {
	local base_ref=$1 files=$2 rules count f p
	rules=$(gh api "repos/$GH_REPO/rules/branches/$base_ref")
	count=$(jq '[.[] | select(.type == "pull_request") | .parameters.required_approving_review_count] | max // 0' <<<"$rules")
	if [ "$count" -gt 0 ]; then
		jq -cn --arg reason "ルールセットが、どの PR にも ${count} 件の承認を求める。" '{required: true, reason: $reason}'
		return
	fi
	while IFS= read -r p; do
		while IFS= read -r f; do
			# shellcheck disable=SC2053 # p はパターンとして当てる
			if [[ $f == ${p//\*\*/*} ]]; then
				jq -cn --arg reason "\`$f\` が、ルールセットの承認の対象のパターン \`$p\` に当たる。" '{required: true, reason: $reason}'
				return
			fi
		done <<<"$files"
	done < <(jq -r '.[] | select(.type == "pull_request") | .parameters.required_reviewers[]?.file_patterns[]' <<<"$rules")
	jq -cn '{required: false, reason: "ルールセットの承認の対象のファイルに触れていない。"}'
}

select_targets() {
	local dir=$1 only=${2:-} prs n head draft base base_ref files ci status conclusion url lock verdict picked=0
	mkdir -p "$dir"
	prs=$(gh pr list --author app/dependabot --state open --limit 100 \
		--json number,headRefOid,isDraft,baseRefOid,baseRefName,files)
	jq -c '.[]' <<<"$prs" | while IFS= read -r pr; do
		n=$(jq -r .number <<<"$pr")
		if [ -n "$only" ] && [ "$n" != "$only" ]; then continue; fi
		head=$(jq -r .headRefOid <<<"$pr")
		draft=$(jq -r .isDraft <<<"$pr")
		if verified_heads "$n" | grep -qx "$head"; then
			echo "#$n: 今の head をもう確かめた" >&2
			continue
		fi
		if [ "$draft" = false ]; then
			gh pr ready --undo "$n" >&2
		fi
		if [ "$picked" -ge "$MAX_PRS" ]; then
			echo "#$n: 1回に確かめる本数(${MAX_PRS})を超えたので、次の回に回す" >&2
			continue
		fi
		ci=$(gh api "repos/$GH_REPO/commits/$head/check-runs?check_name=ci-ok" \
			--jq '.check_runs | sort_by(.id) | last // {} | [.status // "", .conclusion // "", .html_url // ""] | @tsv')
		IFS=$'\t' read -r status conclusion url <<<"$ci"
		if [ "$status" != completed ]; then
			echo "#$n: ci-ok が済んでいない(${status:-無い})ので、次の回に回す" >&2
			continue
		fi
		base=$(jq -r .baseRefOid <<<"$pr")
		base_ref=$(jq -r .baseRefName <<<"$pr")
		files=$(jq -r '.files[].path' <<<"$pr")
		lock='[]'
		if grep -qx '.github/workflows/actions.lock' <<<"$files"; then
			lock=$(check_lock "$base" "$head")
		fi
		if [ "$conclusion" != success ]; then
			verdict=failed
		elif jq -e 'any(.[]; .result != "match")' <<<"$lock" >/dev/null; then
			verdict=held
		else
			verdict=ready
		fi
		jq -cn --argjson number "$n" --arg head "$head" --arg verdict "$verdict" \
			--arg conclusion "$conclusion" --arg url "$url" --argjson lock "$lock" \
			--argjson approve "$(approve "$base_ref" "$files")" \
			'{number: $number, head: $head, verdict: $verdict, ci: {conclusion: $conclusion, url: $url}, lock: $lock, approve: $approve}'
		picked=$((picked + 1))
	done | jq -s . >"$dir/targets.json"
	jq length "$dir/targets.json"
}

lock_rows() {
	jq -r '.[] |
		"| `actions.lock` の `\(.key)` | " +
		(if .result == "match" then "タグ `\(.ref)` のコミットと一致"
		 elif .result == "mismatch" then "一致しない(lockfile は `\(.commit)`、タグ `\(.ref)` は `\(.actual)`)"
		 else "照合できない(上流を読めなかった)" end) +
		" | `\(.command)`(\(.date)) |"'
}

comment_body() {
	local t=$1 summary=$2 head verdict short
	head=$(jq -r .head <<<"$t")
	verdict=$(jq -r .verdict <<<"$t")
	short=${head:0:7}
	echo "## Dependabot の更新の確認"
	echo
	case $verdict in
	ready)
		echo "- マージしてよい"
		echo "    - 今の head(\`$short\`)で \`ci-ok\` が成功したので、Ready にした。"
		;;
	failed)
		echo "- マージしない"
		echo "    - 今の head(\`$short\`)で \`ci-ok\` が落ちたので、Draft のままにした。"
		echo "    - 原因と対応の案は、下の「CI が落ちた原因」にある。"
		;;
	held)
		echo "- 人間が lockfile を読むまでマージしない"
		echo "    - 今の head(\`$short\`)で \`ci-ok\` は成功したが、\`actions.lock\` の commit を照合できなかったので、Draft のままにした。"
		echo "    - 下の表の、一致しない行と照合できない行を読み、問題が無ければ Ready にしてからマージする。"
		;;
	esac
	echo "- Approve"
	jq -r 'if .approve.required then "    - 要る。\(.approve.reason)" else "    - 要らない。\(.approve.reason)" end' <<<"$t"
	echo
	echo "### 確認したこと"
	echo
	echo "| 項目 | 結果 | 根拠 |"
	echo "|---|---|---|"
	jq -r '"| CI(ビルド・テスト・生成物・依存の脆弱性) | " + (if .ci.conclusion == "success" then "成功" else "失敗(\(.ci.conclusion))" end) + " | [ci-ok の実行](\(.ci.url)) |"' <<<"$t"
	jq '.lock' <<<"$t" | lock_rows
	echo
	# スキルの文章にマーカーの形が紛れても、マーカーとして読まれないようにする。
	sed -e 's/<!--/\&lt;!--/g' "$summary"
	echo
	echo "<!-- dependabot-verify $verdict head=$head -->"
}

publish() {
	local dir=$1 t n head now summary body
	body=$(mktemp)
	jq -c '.[]' "$dir/targets.json" | while IFS= read -r t; do
		n=$(jq -r .number <<<"$t")
		head=$(jq -r .head <<<"$t")
		now=$(gh pr view "$n" --json headRefOid,state --jq 'if .state == "OPEN" then .headRefOid else "" end')
		if [ "$now" != "$head" ]; then
			echo "#$n: 確かめたあとに head が変わったか閉じたので、書かない" >&2
			continue
		fi
		summary="$dir/summaries/$n.md"
		if [ ! -s "$summary" ]; then
			echo "#$n: 内容のまとめが無いので、書かない(次の回にもう一度確かめる)" >&2
			continue
		fi
		comment_body "$t" "$summary" >"$body"
		# Ready にしてからマーカーを書く。逆の順で Ready にできずに止まると、マーカーがあるので次の回も選ばれず、Draft のまま残るためである。
		if [ "$(jq -r .verdict <<<"$t")" = ready ]; then
			gh pr ready "$n" >&2
		fi
		gh pr comment "$n" --body-file "$body" >&2
	done
}

case ${1:-} in
select) select_targets "$2" "${3:-}" ;;
publish) publish "$2" ;;
*)
	echo "使い方: $0 select <作業のディレクトリ> [PR の番号] | publish <作業のディレクトリ>" >&2
	exit 2
	;;
esac
