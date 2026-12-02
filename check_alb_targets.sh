#!/usr/bin/env bash
# ALBの登録ターゲットと、関連EC2の公開IPを読み取り専用で調査する。
# 必要: bash / AWS CLI v2 / Python 3.8以上。aws login済みで実行する。
# 保存名: check_alb_targets.sh（UTF-8・LF改行）
# 配置先: 前回のexport_alb_templates.shと同じディレクトリ。
# 実行例: bash check_alb_targets.sh ./alb_templates_前回の出力フォルダ
# 入力: 前回の出力フォルダ直下の各番号フォルダにある01_alb.json。
# 出力: このシェルと同じ場所に作るalb_target_audit_から始まるフォルダ。
# results.csvはExcel用UTF-8 BOM付き。rawにはAPI結果、エラーを保存する。
# 終了コード: 0=調査完了、1=未確認/取得エラーあり、2=起動条件の不備。
# 公開IPの有無は、インターネット到達可否や公開IP解除の承認を意味しない。
# IP型ターゲットから特定したEC2は候補として扱い、REVIEWで記録する。
set -eu
command -v python3 >/dev/null || { echo 'python3が必要です。' >&2; exit 2; }
audit_script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
exec python3 - "$audit_script_dir" "$@" <<'PY'
import csv
import datetime
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

def stop(message):
    print(message, file=sys.stderr)
    sys.exit(2)

if len(sys.argv) != 3:
    stop('使用方法: bash check_alb_targets.sh 前回の出力フォルダ')
if not shutil.which('aws'):
    stop('AWS CLIが見つかりません。')

script_dir = Path(sys.argv[1])
source = Path(sys.argv[2]).expanduser()
if not source.is_absolute() and not source.exists():
    source = script_dir / source
source = source.resolve()
files = sorted(source.glob('*/01_alb.json'))
if not files:
    stop('指定フォルダに */01_alb.json がありません。')
if (source / 'results.tsv').exists():
    with (source / 'results.tsv').open(encoding='utf-8-sig', newline='') as f:
        expected = len(list(csv.DictReader(f, delimiter='\t')))
    if expected != len(files):
        stop('前回のresults.tsvの件数と01_alb.jsonの数が不一致です。入力を確認してください。')

os.umask(0o077)
out = Path(tempfile.mkdtemp(prefix='alb_target_audit_', dir=str(script_dir)))
raw = out / 'raw'
raw.mkdir()
env = dict(os.environ, AWS_PAGER='', AWS_CLI_AUTO_PROMPT='off')
sequence = 0
cache = {}
counts = {}

class AuditError(Exception):
    pass

def now():
    return datetime.datetime.now(datetime.timezone.utc).isoformat()

# API結果は加工前のJSONを保存。失敗を空の結果として扱わない。
def api(region, service, operation, *args):
    global sequence
    sequence += 1
    base = raw / ('%04d_%s' % (sequence, operation))
    command = ['aws', service, operation, *args, '--output', 'json', '--no-cli-pager']
    if region:
        command += ['--region', region]
    with (out / 'commands.log').open('a', encoding='utf-8') as log:
        log.write(now() + ' ' + shlex.join(command) + '\n')
    with base.with_suffix('.json').open('w', encoding='utf-8') as stdout:
        with base.with_suffix('.stderr.log').open('w', encoding='utf-8') as stderr:
            try:
                code = subprocess.run(command, stdout=stdout, stderr=stderr,
                                      env=env, timeout=180).returncode
            except subprocess.TimeoutExpired:
                code = 124
    with (out / 'commands.log').open('a', encoding='utf-8') as log:
        log.write('exit_code=%s\n' % code)
    if code:
        raise AuditError('%s失敗: %s.stderr.log (exit=%s)' % (operation, base.name, code))
    try:
        return json.loads(base.with_suffix('.json').read_text(encoding='utf-8-sig'))
    except (ValueError, OSError) as exc:
        raise AuditError('API結果JSONを読めません: ' + base.name) from exc

try:
    account = api('', 'sts', 'get-caller-identity')['Account']
except (AuditError, KeyError) as exc:
    stop('認証確認に失敗しました: %s\n保存先: %s' % (exc, out))

fields = ['Account', 'Region', 'ALBName', 'ALBArn', 'TargetGroup', 'TargetGroupArn',
          'TargetType', 'RegisteredCount', 'TargetRegistered', 'TargetId', 'Port',
          'Health', 'HealthReason', 'EC2Id', 'EC2Name', 'EC2State', 'HasPublicIPv4',
          'PublicIPv4', 'ElasticIPs', 'IPv6', 'Result', 'Detail']
handle = (out / 'results.csv').open('w', encoding='utf-8-sig', newline='')
writer = csv.DictWriter(handle, fieldnames=fields)
writer.writeheader()

def emit(row, result, detail=''):
    row = dict(row, Result=result, Detail=detail)
    row.setdefault('HasPublicIPv4', 'UNKNOWN')
    writer.writerow(row)
    handle.flush()
    counts[result] = counts.get(result, 0) + 1

def joined(values):
    return ';'.join(sorted(set(v for v in values if v)))

# 同じEC2が複数ターゲットグループにある場合は、取得済み結果を再利用する。
def ec2_info(region, instance_id):
    key = (region, instance_id)
    if key in cache:
        return cache[key]
    data = api(region, 'ec2', 'describe-instances', '--instance-ids', instance_id)
    instances = [i for r in data.get('Reservations', []) for i in r.get('Instances', [])]
    if len(instances) != 1 or instances[0].get('InstanceId') != instance_id:
        raise AuditError('EC2を一意に確認できません: ' + instance_id)
    instance = instances[0]
    enis = api(region, 'ec2', 'describe-network-interfaces', '--filters',
               'Name=attachment.instance-id,Values=' + instance_id)['NetworkInterfaces']
    if not enis:
        raise AuditError('EC2のENIを確認できません。終了済み等の状態も確認: ' + instance_id)
    ids = [e['NetworkInterfaceId'] for e in enis]
    expected_ids = {e['NetworkInterfaceId'] for e in instance.get('NetworkInterfaces', [])}
    if not expected_ids.issubset(set(ids)):
        raise AuditError('EC2詳細とENI一覧が不一致です: ' + instance_id)
    addresses = api(region, 'ec2', 'describe-addresses', '--filters',
                    'Name=network-interface-id,Values=' + ','.join(ids))['Addresses']
    public = [instance.get('PublicIpAddress')]
    ipv6 = []
    for eni in enis:
        public.append(eni.get('Association', {}).get('PublicIp'))
        for private in eni.get('PrivateIpAddresses', []):
            public.append(private.get('Association', {}).get('PublicIp'))
        ipv6 += [v['Ipv6Address'] for v in eni.get('Ipv6Addresses', [])]
    public += [a.get('PublicIp') for a in addresses]
    result = {
        'EC2Id': instance_id,
        'EC2Name': next((t['Value'] for t in instance.get('Tags', []) if t['Key'] == 'Name'), ''),
        'EC2State': instance.get('State', {}).get('Name', ''),
        'HasPublicIPv4': 'YES' if any(public) else 'NO',
        'PublicIPv4': joined(public),
        'ElasticIPs': joined(a.get('PublicIp') for a in addresses),
        'IPv6': joined(ipv6)
    }
    cache[key] = result
    return result

print('入力: %s\nALB情報ファイル: %s件\n出力: %s' % (source, len(files), out), flush=True)
for index, saved in enumerate(files, 1):
    row = {'Account': account, 'TargetRegistered': 'UNKNOWN'}
    try:
        old = json.loads(saved.read_text(encoding='utf-8-sig'))['LoadBalancers']
        if len(old) != 1 or old[0].get('Type') != 'application':
            raise AuditError('ALB情報が不正です: ' + str(saved))
        alb = old[0]
        arn = alb['LoadBalancerArn']
        match = re.fullmatch(r'arn:[^:]+:elasticloadbalancing:([^:]+):(\d{12}):loadbalancer/app/.+', arn)
        if not match:
            raise AuditError('ALB ARNの形式が不正です。')
        region, owner = match.groups()
        row.update(Region=region, ALBName=alb['LoadBalancerName'], ALBArn=arn)
        if owner != account:
            raise AuditError('ログイン先とALBのAWSアカウントが不一致です。')
        print('[%s/%s] %s' % (index, len(files), row['ALBName']), flush=True)
        # 以前のファイルだけで現在の存在を判断せず、ARNで再照会する。
        api(region, 'elbv2', 'describe-load-balancers', '--load-balancer-arns', arn)
        groups = api(region, 'elbv2', 'describe-target-groups', '--load-balancer-arn', arn)['TargetGroups']
        if not groups:
            emit(dict(row, TargetRegistered='NO', HasPublicIPv4='N/A'),
                 'NO_TARGET_GROUPS', '現在、このALBに関連付くターゲットグループなし。')
            continue
    except (AuditError, ValueError, KeyError, OSError) as exc:
        emit(row, 'ERROR', str(exc))
        continue
    for group in groups:
        tg = dict(row, TargetGroup=group['TargetGroupName'], TargetGroupArn=group['TargetGroupArn'],
                  TargetType=group['TargetType'])
        try:
            targets = api(region, 'elbv2', 'describe-target-health',
                          '--target-group-arn', group['TargetGroupArn'])['TargetHealthDescriptions']
        except (AuditError, KeyError) as exc:
            emit(tg, 'ERROR', str(exc))
            continue
        tg['RegisteredCount'] = len(targets)
        if not targets:
            emit(dict(tg, TargetRegistered='NO', HasPublicIPv4='N/A'),
                 'NO_TARGETS', 'ターゲットグループは存在するが登録ターゲットなし。')
        for target in targets:
            item = dict(tg, TargetRegistered='YES', TargetId=target['Target']['Id'],
                        Port=target['Target'].get('Port', ''),
                        Health=target.get('TargetHealth', {}).get('State', ''),
                        HealthReason=target.get('TargetHealth', {}).get('Reason', ''))
            kind, target_id = group['TargetType'], item['TargetId']
            try:
                if kind == 'lambda':
                    emit(dict(item, HasPublicIPv4='N/A'), 'NOT_EC2', '登録先はLambda。')
                    continue
                if kind == 'instance':
                    instance_id = target_id
                elif kind == 'ip':
                    # IPが重複するVPCやコンテナもあるため、IP照合は候補として扱う。
                    name = 'ipv6-addresses.ipv6-address' if ':' in target_id else 'addresses.private-ip-address'
                    candidates = api(region, 'ec2', 'describe-network-interfaces', '--filters',
                                     'Name=%s,Values=%s' % (name, target_id))['NetworkInterfaces']
                    if len(candidates) != 1:
                        emit(item, 'REVIEW', 'IPに一致するENIが0件または複数。別VPC・別アカウント等を確認。')
                        continue
                    instance_id = candidates[0].get('Attachment', {}).get('InstanceId')
                    if not instance_id:
                        emit(item, 'REVIEW', '一致ENIにEC2 IDなし。コンテナ等の構成資料を確認。')
                        continue
                else:
                    emit(item, 'REVIEW', 'EC2として自動判定できないターゲット種別。')
                    continue
                item['EC2Id'] = instance_id
                item.update(ec2_info(region, instance_id))
                if kind == 'ip':
                    emit(item, 'REVIEW', 'IPからのEC2候補。ネットワーク・コンテナ構成と照合が必要。')
                else:
                    emit(item, 'OK', '取得成功。正常性はHealth列で判断。公開IP解除の対象かは別途照合。')
            except (AuditError, KeyError, ValueError) as exc:
                emit(item, 'ERROR', str(exc))

handle.close()
(out / 'run_info.json').write_text(json.dumps({
    'FinishedUTC': now(), 'Input': str(source), 'Account': account,
    'ALBFiles': len(files), 'APICalls': sequence, 'ResultCounts': counts
}, ensure_ascii=False, indent=2), encoding='utf-8')
print('\n結果: %s\n件数（結果行単位）: %s' % (out / 'results.csv', counts))
print('OKは取得成功を意味します。healthy/登録ありだけで業務利用中とは断定できません。')
print('登録ありでもEC2の存在確認失敗はERRORです。未確認を公開IPなしと判断しないでください。')
sys.exit(1 if counts.get('ERROR') or counts.get('REVIEW') else 0)
PY
