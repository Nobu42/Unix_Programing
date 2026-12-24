# FCLテスト環境 CloudFormationテンプレート修正手順

## 1. 作業目的

AWSの現行CloudFormationテンプレートを基に作成した変更セット作成成功済みファイルと、Gitリポジトリのテンプレートとの差分を解消する。

## 2. 修正内容

| 修正対象 | 修正前 | 修正後 | 件数 |
|---|---|---|---:|
| ALB参照先 | TestFclRepUsgHttpsEAlbStack | TestFclRepFclHttpsEAlbStack | 6 |
| SFTP用NLB | EnvName: Prod | EnvName: !Ref EnvName | 1 |

- 合計7か所
- Git側の日本語コメントを維持
- 文字コードUTF-8を維持
- 改行コードCRLFを維持

## 3. mainの最新化とブランチ作成

```bash
# リポジトリに移動
cd ~/infra-efs-cfn

# 作業中の変更がないことを確認
git status

# mainブランチに移動
git switch main

# mainの最新化
git pull --ff-only origin main

# 作業ブランチ作成
git switch -c feature/fix_tfcl_loadbalancer_stack-20261223

# 作業ブランチ確認
git branch --show-current
```

未コミットの変更がある場合やコマンドが失敗した場合は作業を停止する。

## 4. Perlによるテンプレート修正

```bash
(
set -e

# 対象ファイル指定
FILE=0_Stack/tfcl/3_TestFclLoadBalancerStack.yml

# 作業ブランチの確認
[ "$(git branch --show-current)" = "feature/fix_tfcl_loadbalancer_stack-20261223" ] || exit 1

# 対象ファイルに未コミットの変更があれば停止
git diff --quiet HEAD -- "$FILE" || exit 1

# 一時ファイル作成
TMP=$(mktemp)
trap 'rm -f "$TMP"' EXIT

# 改行コードを維持して7か所を修正
perl -ne '
  if (/^( *)(\w+):\s*$/ && (!defined $depth || length($1) <= $depth)) {
    $active = $2 eq "TestUwpSftpENlbStack";
    $depth = length $1 if $active;
  }

  # ALB参照先6か所
  s/^( *- +)TestFclRepUsgHttpsEAlbStack(?=\s*$)/${1}TestFclRepFclHttpsEAlbStack/ and ++$refs;

  # SFTP用NLBのEnvNameのみ修正
  if ($active) {
    s/^( +EnvName: +)Prod(?=\s*$)/${1}!Ref EnvName/ and ++$env;
  }

  print;

  END {
    die "ERROR: ALB=$refs EnvName=$env\n"
      unless $refs == 6 && $env == 1;
    print STDERR "OK: ALB=6 EnvName=1\n";
  }
' "$FILE" > "$TMP"

# 修正件数が一致した場合のみ反映
cat "$TMP" > "$FILE"

# 修正結果確認
git diff --stat
git diff --numstat

# 文字コード・改行コード確認
file "$FILE"
)
```

## 5. AWSベースの正常ファイルとの比較

```bash
# 比較対象ファイル指定
FILE=0_Stack/tfcl/3_TestFclLoadBalancerStack.yml
AWS=~/diff_CFN/TestFclLoadBalancerStack_modified.yml

# コメント・空行・改行コードを除外して比較
diff -u --strip-trailing-cr -Z "$FILE" "$AWS" \
  | grep -E '^[+-]' \
  | grep -vE '^(\+\+\+|---|[+-][[:space:]]*#|[+-][[:space:]]*$)' \
  > ~/diff_CFN/diff_after.txt

# 残りの差分件数確認
wc -l ~/diff_CFN/diff_after.txt

# 差分内容確認（最大20行）
head -20 ~/diff_CFN/diff_after.txt
```

## 6. Git差分確認

```bash
# 変更ファイル確認
git status

# 変更行数確認
git diff --stat
git diff --numstat

# 修正箇所のみ表示
git diff -U0 -- 0_Stack/tfcl/3_TestFclLoadBalancerStack.yml
```

## 7. 期待する結果

```text
OK: ALB=6 EnvName=1

7       7       0_Stack/tfcl/3_TestFclLoadBalancerStack.yml

0 /home/nhoriuchi6/diff_CFN/diff_after.txt

1 file changed, 7 insertions(+), 7 deletions(-)
```

## 8. 確認項目

- [ ] 作業ブランチが正しいこと
- [ ] 変更対象が1ファイルのみであること
- [ ] ALB参照先の修正が6か所であること
- [ ] SFTP用NLBのEnvNameの修正が1か所であること
- [ ] EnvNameがAWS現行テンプレートと一致すること
- [ ] 追加7行・削除7行であること
- [ ] 日本語コメントが維持されていること
- [ ] 改行コードCRLFが維持されていること
- [ ] 比較コマンドにエラーがないこと
- [ ] AWSベースの正常ファイルとの設定差分が0行であること

## 9. 作業停止位置

上記の確認完了後、一旦作業を停止する。

コミット・push・PR作成・CloudFormation変更セットの実行はまだ行わない。
