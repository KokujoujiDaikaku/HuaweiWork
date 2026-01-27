#!/bin/bash

# 字段解析
: <<'COMMENT'
参数规范：
-ns：必选，指定需要更改的pvc的命名空间，程序会对该命名空间下的所有pvc进行操作
-sip：必选，指定存储的管理IP
-port：非必选，指定存储的端口号，默认为8088
需交互式输入信息：
存储用户名、存储密码、增加的客户端IPs
错误码规范：
0：脚本执行完成，正常退出
1：命令行格式错误
2：POST请求响应失败
3：POST返回参数解析失败
127：脚本不存在
COMMENT

storage_port="8088"

while [[ $# -gt 0 ]]; do
    case "$1" in
        -ns)
            if [[ -z "$2" ]]; then
                echo "[create-client][ERROR] must has -ns <name-space>."
                exit 1
            fi
            name_space="$2"
            shift 2
            ;;
        -sip)
            if [[ -z "$2" ]]; then
                echo "[create-client][ERROR] must has -sip <storage_ip>."
                exit 1
            fi
            storage_ip="$2"
            shift 2
            ;;
        -port)
            if [[ -z "$2" ]]; then
                echo "[create-client][ERROR] must has -port <storage_port>."
                exit 1
            fi
            storage_port="$2"
            shift 2
            ;;
        *)
            echo "[create-client][ERROR] wrong input '$1'"
            echo "[create-client][ERROR] legal command: $0 -ns <name_space> -sip <storage_ip>"
            exit 1
            ;;
    esac
done

# 检查必选参数
if [[ -z "${name_space}" ]];then
    echo "[create-client][ERROR] must has -ns."
    echo "[create-client][ERROR] use: $0 -ns <name_space> -sip <storage_ip>"
fi
if [[ -z "${storage_ip}" ]];then
    echo "[create-client][ERROR] must has -sip."
    echo "[create-client][ERROR] use: $0 -ns <name_space> -sip <storage_ip>"
fi

# 交互式输入存储信息
echo "===== Please input storage infos ====="

# 输入存储用户名
read -p "Please input storage user: " storage_user
if [[ -z "$storage_user" ]]; then
    echo "[create-client][ERROR] storage user can't be empty, please input again."
    exit 1
fi
# 输入存储账户密码
read -s -p "Please input the storage password of ${storage_user}: " storage_pwd
echo
if [[ -z "$storage_pwd" ]]; then
    echo "[create-client][ERROR] storage password can't be empty, please input again."
    exit 1
fi
# 输入NFS客户端IPs
read -p "Please input nfs client ips(use space ' ' to connect) or *: " nfs_ips
echo
if [[ -z "$nfs_ips" ]]; then
    echo "[create-client][ERROR] client ips can't be empty, please input again."
fi

# 解析nfs_ips
ip_array=(${nfs_ips})
for i in "${!ip_array[@]}"; do
    if [[ ${ip_array[$i]} =~ ^(\*|((25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?)\.){3}(25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?))$ ]]; then
        continue
    else
        echo "[create-client][ERROR] wrong ips input: ${nfs_ips}"
        exit 1
    fi
done

# 获取存储鉴权信息
get_storage_ca() {
    # 执行curl POST请求，捕获所有响应
    post_url="https://${storage_ip}:${storage_port}/deviceManager/rest/xxx/sessions"
    echo "[post-token][INFO] start get storage token. URL: ${post_url}"
    full_response=$(curl -k -D - ${post_url} -X POST \
        -H "content-Type:application/json" \
        -d "{\"username\":\"${storage_user}\",\"password\":\"${storage_pwd}\",\"scope\":\"0\"}" -v)
    echo "[post-token][INFO]POST response: ${full_response}"
    
    # 验证请求是否通过
    http_status=$(echo "${full_response}" | grep -Ei "^HTTP/[0-9.]+" | awk '{print $2}')
    if [ -z "${http_status}" ] || [ "${http_status}" != "200" ]; then
        echo "[post-token][ERROR] POST failed! HTTP status: ${http_status}."
        exit 2
    fi

    # 提取所需的session
    session_str=$(echo "${full_response}" | \
        grep -Ei "^Set-Cookie: session=" | \
        sed -e 's/^Set-Cookie: //g' -e 's/\r//g' )
    if [ -z "${session_str}" ]; then
        echo "[post-token][ERROR] get session failed, please check storage response."
        exit 3
    fi

    # 提取body中的JSON部分
    json_body=$(echo "${full_response} | sed -n '/^\{/,$p'")
    if [ -z "${json_body}" ]; then
        echo "[post-token][ERROR] get POST data failed, please check storage response."
        exit 3
    fi

    # 提取deviceid
    device_id=$(echo "${json_body}" | \
        sed -e 's/[[:space:]]//g' | \
        sed -n 's/.*"deviceid":"\([^"]*\)".*/\1/p')
    if [ -z "${device_id}" ]; then
        echo "[post-token][ERROR] get deviceid failed, please check storage response."
        exit 3
    fi

    # 提取iBaseToken
    i_base_token=$(echo "${json_body}" | \
        sed -e 's/[[:space:]]//g' | \
        sed -n 's/.*"iBaseToken":"\([^"]*\)".*/\1/p')
    if [ -z "${device_id}" ]; then
        echo "[post-token][ERROR] get deviceid failed, please check storage response."
        exit 3
    fi
}

# 获取k8s集群的pvc信息
get_pv() {
    pv_array=($(kubectl get pvc -n "${name_space}" -o jsonpath='{range .items[*]}{.spec.volumeName}{"\n"}{end}' | grep -v "^$"))
}

# 发送get请求
request_get() {
    local get_url=$1
    local response_key=$2
    local get_response=$(curl -ksi ${get_url} -X GET \
        -H "iBaseToken: ${i_base_token}" \
        -H "Cookie: ${session_str}")
    
    # 提取body部分
    local get_json_body=$(echo "${get_response} | sed -n '/^\{/,$p'")
    if [ -z "${get_json_body}" ]; then
        echo "[post-token][ERROR] get POST data failed, please check storage response."
        exit 3
    fi

    # 提取所需的值
    local res_value=$(echo "${get_json_body}" | \
        sed -e 's/[[:space:]]//g' | \
        sed -n "s/.*\"${response_key}\":\"*\([^,\}\"]*\)\"*.*/\1/p")
    if [ -z "${res_value}" ]; then
        echo "[post-token][ERROR] get deviceid failed, please check storage response."
        exit 3
    fi

    return ${res_value}
}

# 发送post请求
request_post() {
    local post_url=$1
    local response_key=$2
    local get_response=$(curl -ksi ${get_url} -X POST \
        -H "iBaseToken: ${i_base_token}" \
        -H "Cookie: ${session_str}")
    
    # 提取body部分
    local get_json_body=$(echo "${get_response} | sed -n '/^\{/,$p'")
    if [ -z "${get_json_body}" ]; then
        echo "[post-token][ERROR] get POST data failed, please check storage response."
        exit 3
    fi

    # 提取所需的值
    local res_value=$(echo "${get_json_body}" | \
        sed -e 's/[[:space:]]//g' | \
        sed -n "s/.*\"${response_key}\":\"*\([^,\}\"]*\)\"*.*/\1/p")
    if [ -z "${res_value}" ]; then
        echo "[post-token][ERROR] get deviceid failed, please check storage response."
        exit 3
    fi

    return ${res_value}
}

# 增加nfs客户端
create_nfs() {
    for pv_name in "${pv_array[@]}"; do
        pv_id=$(request_get "https://${storage_ip}:${storage_port}/deviceManager/rest/${device_id}/filesystem?filter=NAME:${pv_name##*-}\&selectFields=ID" "ID")
        echo pv name: ${pv_name},id: ${pv_id}
    done
}

get_storage_ca
get_pv
