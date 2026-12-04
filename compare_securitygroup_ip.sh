# 1つのSGのJSONを対象に、直書きIPv4・TCP/80と443の個別指定ルールを比較する。
(
export LC_ALL=C

# 使用者が入力したJSONのファイル名・パスを変数に保存する。
read -r -p "CloudFormationのJSONファイル名またはパス: " template_file || exit 2

# 指定されたファイルが存在するか確認する。
[ -f "$template_file" ] || {
  printf 'ファイルが見つかりません: %s\n' "$template_file" >&2
  exit 2
}

# BOM・CR・コメント・空白を除去し、単独IPに/32を付けて重複を除く。
norm() { awk '{sub(/^\357\273\277/, ""); sub(/\r$/, ""); sub(/#.*/, ""); gsub(/^[ \t]+|[ \t]+$/, "")} NF {print $0 (index($0,"/") ? "" : "/32")}' | sort -u; }

# 許可IP一覧を読み込む。
a=$(norm < allowed_ips.txt) || exit 2

for p in 80 443; do
  # SG本体と独立したIngressリソースから、対象ポートのCidrIpを抽出する。
  s=$(jq -r --argjson p "$p" '
    .Resources[]
    | (select(.Type=="AWS::EC2::SecurityGroup").Properties.SecurityGroupIngress[]?,
       select(.Type=="AWS::EC2::SecurityGroupIngress").Properties)
    | select((.IpProtocol|tostring)=="tcp" or (.IpProtocol|tostring)=="6")
    | select((.FromPort|tonumber)==$p and (.ToPort|tonumber)==$p)
    | .CidrIp // empty
    | if type=="string" then . else error("CidrIp must be a literal string") end
  ' "$template_file") || exit 2

  # 対象のIPv4ルールがないポートは比較しない。
  [ -n "$s" ] || continue
  printf '\nTCP/%s\n' "$p"

  # 「-」はJSONにだけあるIP、「+」は許可一覧にだけあるIPを示す。
  diff -u --label JSON --label ALLOWED \
    <(printf '%s\n' "$s" | norm) \
    <(printf '%s\n' "$a")
done
)
