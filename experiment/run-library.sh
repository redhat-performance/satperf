#!/bin/bash

set -o pipefail
###set -x
set -e


# We need to add an ID to run-bench runs to be able to filter out results from multiple runs. This ID will be appended as
# the last field of lines in measurement.log file.
# The ID should be passed as a argument to the run-bench.sh. If there is no argument passed, default ID will be
# generated based on the current date and time.
[[ -n $marker ]] || marker="${2:-run-$(date -u -Iseconds)}"

branch="${PARAM_branch:-satcpt}"
inventory="${PARAM_inventory:-conf/contperf/inventory.${branch}.ini}"
product="${PARAM_product:-satellite}"
if [[ "$product" == 'satellite' ]]; then
    if [[ -z "${PARAM_sat_version:-}" ]]; then
        if [[ -n "${BUILD_URL:-}" ]]; then
            echo "ERROR: PARAM_sat_version is empty in CI; refusing to fall back to 'stream'" >&2
            exit 1
        fi
        echo "WARNING: PARAM_sat_version is empty, falling back to 'stream'" >&2
        PARAM_sat_version=stream
    fi
    sat_version="$PARAM_sat_version"
elif [[ "$product" == 'foreman' ]]; then
    foreman_version="${PARAM_foreman_version:-nightly}"
    katello_version="${PARAM_katello_version:-nightly}"
fi

opts="${opts:-"-i $inventory --forks 25"}"
opts_adhoc="${opts_adhoc:-$opts}"

enable_iop="${PARAM_enable_iop:-true}"

content_host_base_image="${PARAM_content_host_base_image:-ubi-init-smallest-satellite_client}"

export logs="${logs:-${marker}}"
run_lib_dryrun=false

# Requirements check
#if ! type bc >/dev/null; then
#    echo 'ERROR: bc not installed' >&2
#    exit 1
#fi
if ! type ansible >/dev/null; then
    echo 'ERROR: ansible not installed' >&2
    exit 1
fi
# if ! type rpmdev-vercmp >/dev/null; then
#     echo 'ERROR: rpmdev-vercmp (from rpmdevtools) not installed' >&2
#     exit 1
# fi

function _vercmp() {
    # Return values mimic `rpmdev-vercmp` ones
    if [[ "$1" == "$2" ]]; then
        return 0
    elif [[ "$1" == 'stream' ]]; then
        return 11
    elif [[ "$2" == 'stream' ]]; then
        return 12
    else
        ver1="$( echo "$1" | sed 's/^\(satellite\|katello\)-//' | sed 's/^\([^-]\+\)-.*$/\1/' )"
        ver2="$( echo "$2" | sed 's/^\(satellite\|katello\)-//' | sed 's/^\([^-]\+\)-.*$/\1/' )"

#         rpmdev-vercmp "$ver1" "$ver2"

        # FIXME: This parser sucks. Would be better to have rpmdev-vercmp once
        # CID-5112 is resolved
        # echo "Comparing $ver1 vs. $ver2"
        ver1_1="$( echo "$ver1" | cut -d '.' -f 1 )"
        ver1_2="$( echo "$ver1" | cut -d '.' -f 2 )"
        ver1_3="$( echo "$ver1" | cut -d '.' -f 3 )"
        vers1=( $ver1_1 $ver1_2 $ver1_3 )
        ver2_1="$( echo "$ver2" | cut -d '.' -f 1 )"
        ver2_2="$( echo "$ver2" | cut -d '.' -f 2 )"
        ver2_3="$( echo "$ver2" | cut -d '.' -f 3 )"
        vers2=( $ver2_1 $ver2_2 $ver2_3 )

        for i in 0 1 2; do
            sub_vers1="${vers1[$i]}"
            sub_vers2="${vers2[$i]}"
            # echo "Comparing item $sub_vers1 vs. $sub_vers2"
            if [[ ( "$sub_vers1" != 'stream' && "$sub_vers1" != 'foremanctl' ) &&
              ( "$sub_vers2" != 'stream' && "$sub_vers2" != 'foremanctl' ) ]]; then
                if (( sub_vers1 > sub_vers2 )); then
                    return 11
                elif (( sub_vers1 < sub_vers2 )); then
                    return 12
                fi
            elif [[ ( "$sub_vers1" == 'stream' || "$sub_vers1" == 'foremanctl' ) &&
              ( "$sub_vers2" != 'stream' && "$sub_vers2" != 'foremanctl' ) ]]; then
                return 11
            elif [[ ( "$sub_vers1" != 'stream' && "$sub_vers1" != 'foremanctl' ) &&
              ( "$sub_vers2" == 'stream' || "$sub_vers2" == 'foremanctl' ) ]]; then
                return 12
            fi
        done
        return 0
    fi
}

function vercmp_gt() {
    # Check if first parameter is greater than second using version string comparision
    _vercmp "$1" "$2"
    local rc=$?
    (( rc == 11 )) && return 0 || return 1
}

function vercmp_ge() {
    # Check if first parameter is greater or equal than second using version string comparision
    _vercmp "$1" "$2"
    local rc=$?
    (( rc == 11 || rc == 0 )) && return 0 || return 1
}

function vercmp_lt() {
    # Check if first parameter is lesser than second using version string comparision
    _vercmp "$1" "$2"
    local rc=$?
    (( rc == 12 )) && return 0 || return 1
}

function vercmp_le() {
    # Check if first parameter is lesser or equal than second using version string comparision
    _vercmp "$1" "$2"
    local rc=$?
    (( rc == 12 || rc == 0 )) && return 0 || return 1
}

# Derive deployment method when not set by the caller.
if [[ -z "${deployment_method:-}" ]]; then
    deployment_method=rpm
    if [[ "$product" == 'satellite' ]]; then
        if vercmp_lt "$sat_version" '6.20.0'; then
            deployment_method=rpm
        else
            deployment_method=container
        fi
    elif [[ "$product" == 'foreman' ]]; then
        if vercmp_le "$foreman_version" '3.19'; then
            deployment_method=rpm
        else
            deployment_method=container
        fi
    fi
fi

function get_inventory_var() {
    local inventory_var=$1
    local group="${2:-satellite6}"

    ansible $opts_adhoc \
      -m ansible.builtin.debug \
      -a "var=$inventory_var" \
      $group |
      sed -E 's/.*[[:space:]]*=>[[:space:]]*\{/\{/' |
      jq -r --arg INVENTORY_VAR "$inventory_var" '.[$INVENTORY_VAR]'
}

function get_num_hosts() {
    local group=$1

    ansible $opts_adhoc \
      --list-hosts $group 2>/dev/null |
      { grep -vc '^  hosts ' || test $? = 1; }
}

function measurement_row() {
    python3 -c "import csv; import sys; fp=open('$logs/measurement.log','a'); writer=csv.writer(fp); writer.writerow(sys.argv[1:]); fp.close()" "$@"
}

function measurement_add() {
    measurement_row "$@"
    if [[ -z "$skip_measurement" ]] || ! $skip_measurement; then
        status_data_create "$@" &
    fi
}

function measurement_row_field() {
    python3 -c "import csv; import sys; reader=csv.reader(sys.stdin); print list(reader)[0][int(sys.argv[1])-1]" $1
}

function generic_environment_check() {
    extended="${1:-true}"
    restarted="${2:-true}"
    wait_for_ping="${3:-false}"

    export skip_measurement=true

    as 00-info-rpm-qa.log \
      'rpm -qa | sort'

    as 00-info-hostname.log \
      'hostname'

    a 00-info-ip-a.log \
      -a 'ip a' \
      satellite6,capsules,container_hosts

    a 00-check-ping-registration-target.log \
      -a 'ping -c 10 {{ tests_registration_target }}' \
      container_hosts

    if $extended; then
        ap 00-remove-hosts-if-any.log \
          playbooks/satellite/satellite-remove-hosts.yaml

        if (( num_container_hosts > 0 )); then
            {
                ap 00-tierdown-containers.log \
                  ansible-container-host-mgr/tierdown.yaml

                a 00-delete-private-connection.log \
                  -m ansible.builtin.shell \
                  -a 'nmcli con delete {{ private_nic }} 2>/dev/null; echo' \
                  container_hosts

                ap 00-tierup-containers.log \
                  -e "content_host_base_image='$content_host_base_image'" \
                  ansible-container-host-mgr/tierup.yaml
            } &
            tierup_pid=$!
        fi
    fi

    if $restarted; then
        if [[ "$deployment_method" == 'rpm' ]]; then
            as 00-satellite-stop.log \
            'foreman-maintain service stop'

            as 00-satellite-drop-caches.log \
            'sync; echo 3 >/proc/sys/vm/drop_caches'

            as 00-satellite-start.log \
            'foreman-maintain service start'
        else    # $deployment_method == 'container'
            as 00-foremanctl-stop.log \
            'systemctl stop foreman.target'

            as 00-drop-caches.log \
            'sync; echo 3 >/proc/sys/vm/drop_caches'

            as 00-foremanctl-start.log \
            'systemctl start foreman.target'
        fi  # $deployment_method
    fi

    if [[ "$deployment_method" == 'rpm' ]]; then
        as 00-info-rpm-q-katello.log \
          'rpm -q katello'
        katello_rpm="$( tail -n 1 $logs/00-info-rpm-q-katello.log )"
        echo "$katello_rpm" | grep '^katello-[0-9]\.' # make sure it's been detected correctly

        as 00-info-rpm-q-satellite.log \
          'rpm -q satellite || true'
        satellite_rpm="$( tail -n 1 $logs/00-info-rpm-q-satellite.log )"

        log "katello_version = $katello_rpm"
        log "satellite_version = $satellite_rpm"
    fi  # $deployment_method

    $extended && (( num_container_hosts > 0 )) && wait $tierup_pid

    if ! $wait_for_ping; then
        h 00-check-hammer-ping.log \
        'ping'
    else
        while true; do
            set +e

            h 00-check-hammer-ping.log \
            'ping' &&
            break

            set -e
        done
    fi

    if $profiling_enabled; then
        # Create profiling directory
        a 00-set-up-profiling.log \
          -m ansible.builtin.file \
          -a "path=/root/profile state=directory mode=0770" \
          satellite6,capsules,container_hosts
    fi

    unset skip_measurement

    set +e   # Quit "-e" mode as from now on failure is not fatal
}

function get_repo_id() {
    local organization=$1
    local product=$2
    local repo=$3
    local tmp="$( mktemp )"

    h_out "--output yaml repository info --organization '$organization' --product '$product' --name '$repo'" >"$tmp"
    grep '^I[Dd]:' "$tmp" | cut -d ' ' -f 2
    rm -f "$tmp"
}

function status_data_create() {
    # For every measurement, create new status data file, consult with
    # historical data if test result is PASS or FAIL, upload current result
    # to historical storage (ElasticSearch) and add test result to
    # junit.xml for further analysis.

    debug_log="$2.status_data_create_debug"
    (
    set -x

    [[ -n $elasticsearch_host ]] || return 0

    if [ -z "$4" -o -z "$5" ]; then
        echo "WARNING: Either start '$4' or end '$5' timestamps are empty, not going to create status data" >&2
        return 1
    fi

    # Activate tools virtualenv (once per process)
    if [[ -z "$_sdc_venv_active" ]]; then
        source venv/bin/activate
        _sdc_venv_active=1
    fi

    # Load variables
    sd_section="${SECTION:-default}"
    sd_cli=$1; shift
    sd_log="$1"; shift
    sd_rc=$1; shift
    if [[ "$1" =~ [[:digit:]]{4}-[[:digit:]]{2}-[[:digit:]]{2}T[[:digit:]]{2}:[[:digit:]]{2}:[[:digit:]]{2}.*\+[[:digit:]]{2}:[[:digit:]]{2} ]]; then
        sd_start=$1; shift
    else
        sd_start_seconds=$1; shift
        sd_start="$( python3 -c "from datetime import datetime, timezone; print(datetime.fromtimestamp(float('$sd_start_seconds'), tz=timezone.utc).isoformat())" )"
    fi
    if [[ "$1" =~ [[:digit:]]{4}-[[:digit:]]{2}-[[:digit:]]{2}T[[:digit:]]{2}:[[:digit:]]{2}:[[:digit:]]{2}.*\+[[:digit:]]{2}:[[:digit:]]{2} ]]; then
        sd_end=$1; shift
    else
        sd_end_seconds=$1; shift
        sd_end="$( python3 -c "from datetime import datetime, timezone; print(datetime.fromtimestamp(float('$sd_end_seconds'), tz=timezone.utc).isoformat())" )"
    fi
    if [[ "$1" =~ [[:digit:]]+(\.[[:digit:]]+)? ]] && [[ ! "$1" =~ [a-zA-Z] ]]; then
        sd_duration=$1; shift
    elif [[ -n "${sd_end_seconds:-}" ]] && [[ -n "${sd_start_seconds:-}" ]]; then
        sd_duration="$( python3 -c "print(int(float('$sd_end_seconds') - float('$sd_start_seconds')))" )"
    else
        sd_duration="$( python3 -c "from datetime import datetime; s = datetime.fromisoformat('$sd_start'); e = datetime.fromisoformat('$sd_end'); print(int((e - s).total_seconds()))" )"
    fi
    sd_kat_rpm=$1; shift
    [[ -n $sd_kat_rpm ]] || sd_kat_rpm="${_sdc_cached_kat_rpm:-}"
    if [[ -z $sd_kat_rpm ]]; then
        sd_kat_rpm="$( ansible $opts_adhoc \
          -m ansible.builtin.shell \
          -a 'rpm -q katello' \
          satellite6 2>/dev/null |
          tail -n 1 )" || sd_kat_rpm="unknown"
        _sdc_cached_kat_rpm="$sd_kat_rpm"
    fi
    sd_kat_ver_short="$( echo "$sd_kat_rpm" | sed 's#^\(katello-\)\(.*\)\(-.*$\)#\2#g' )"
    sd_kat_ver_y="$( echo "$sd_kat_ver_short" | awk -F'.' '{print $1"."$2}' )"
    sd_sat_rpm=$1; shift
    [[ -n $sd_sat_rpm ]] || sd_sat_rpm="${_sdc_cached_sat_rpm:-}"
    if [[ -z $sd_sat_rpm ]]; then
        sd_sat_rpm="$( ansible $opts_adhoc \
          -m ansible.builtin.shell \
          -a 'rpm -q satellite' \
          satellite6 2>/dev/null |
          tail -n 1 )" || sd_sat_rpm="unknown"
        _sdc_cached_sat_rpm="$sd_sat_rpm"
    fi
    sd_sat_ver_short="$( echo "$sd_sat_rpm" | sed 's#^\(satellite-\)\(.*\)\(-.*$\)#\2#g' )"
    sd_sat_ver_y="$( echo "$sd_sat_ver_short" | awk -F'.' '{print $1"."$2}' )"
    sd_run=$1; shift
    sd_additional=$1

    # Derive testcase name from log name which is descriptive
    if [[ "$sd_log" =~ \.json$ ]]; then
        sd_name="$( basename "$sd_log" .json )"
    elif [[ "$sd_log" =~ \.log$ ]]; then
        sd_name="$( basename "$sd_log" .log )"
    fi
    if [[ -n $STATUS_DATA_FILE ]] && [[ -f "$STATUS_DATA_FILE" ]]; then
        sd_file="$STATUS_DATA_FILE"
    else
        sd_file="$sd_log.json"
        rm -f "$sd_file"
    fi
    if [[ -n $RDD_FILE ]] && [[ -f "$RDD_FILE" ]]; then
        rdd_file="$RDD_FILE"
    else
        rdd_file="$sd_log.rdd.json"
        rm -f "$rdd_file"
    fi
    if [[ -z "$_sdc_cached_hostname" ]] && [[ -n $inventory ]]; then
        _sdc_cached_hostname="$( ansible $opts_adhoc \
          --list-hosts \
          satellite6 2>/dev/null |
          tail -n 1 | sed -e 's/^\s\+//' -e 's/\s\+$//' -e 's/^ *//' )"
    fi
    sd_hostname="${_sdc_cached_hostname:-}"
    workdir_url="${workdir_url:-https://workdir-exporter.example.com/workspace}"
    sd_link="${workdir_url}/${JOB_NAME:-NA}/${sd_log}"

    # Create status data file
    set -x
    status_data.py --status-data-file "$sd_file" --set \
      "id=$sd_run" \
      "name=$sd_section/$sd_name" \
      "parameters.cli=$( echo "$sd_cli" | sed 's/=/__/g' )" \
      "parameters.katello_version=$sd_kat_rpm" \
      "parameters.katello_version-y-stream=$sd_kat_ver_y" \
      "parameters.version=$sd_sat_rpm" \
      "parameters.version-y-stream=$sd_sat_ver_y" \
      "parameters.run=$sd_run" \
      "parameters.hostname=$sd_hostname" \
      "results.log='$sd_log'" \
      "results.rc=$sd_rc" \
      "results.duration=$sd_duration" \
      "results.jenkins.build_url=${BUILD_URL:-NA}" \
      "results.jenkins.node_name=${NODE_NAME:-NA}" \
      "started=$sd_start" \
      "ended=$sd_end" \
      "golden=${GOLDEN:-false}" \
      $sd_additional
    set +x

    # Add monitoring data to the status data file (*.log.json)
    if [[ -n $grafana_host ]] && [[ -n $cluster_read_config ]]; then
        if [[ -z "$_sdc_cached_grafana_nodes" ]]; then
            _sdc_cached_grafana_nodes="$( ansible $opts_adhoc \
              --list-hosts \
              satellite6,capsules 2>/dev/null | \
              grep -v '^  hosts' | \
              sed -e 's/^\s\+//' -e 's/\s\+$//' | sed 's/\./_/g' )"
        fi
        local grafana_nodes="$_sdc_cached_grafana_nodes"

        # Collect monitoring data from all nodes in parallel.
        # Each node writes under measurements.<node_short>.* — separate
        # subtrees, no conflicts — so we merge with jq afterwards.
        local node_pids=()
        local node_files=()
        for grafana_node in $grafana_nodes; do
            local node_sd_file="$( mktemp )"
            cp "$sd_file" "$node_sd_file"
            set -x
            node_short="$( echo $grafana_node | cut -d'_' -f1 )" status_data.py -d \
              --status-data-file "$node_sd_file" \
              --additional $cluster_read_config \
              --monitoring-start $sd_start \
              --monitoring-end $sd_end \
              --grafana-host $grafana_host \
              --grafana-port $grafana_port \
              --grafana-prefix $grafana_prefix \
              --grafana-datasource $grafana_datasource \
              --grafana-interface $grafana_interface \
              --grafana-token $grafana_token \
              --grafana-node $grafana_node &
            set +x
            node_pids+=($!)
            node_files+=("$node_sd_file")
        done
        for pid in "${node_pids[@]}"; do
            wait "$pid"
        done

        for node_file in "${node_files[@]}"; do
            jq -s '.[0] * .[1]' "$sd_file" "$node_file" > "${sd_file}.tmp" \
              && mv "${sd_file}.tmp" "$sd_file"
            rm -f "$node_file"
        done
        [[ -f "${sd_file}.tmp" ]] && rm -f "${sd_file}.tmp"
    fi

    # Only continue uploading results to ES and RP if `GOLDEN`
    [[ "$GOLDEN" == 'true' ]] || return 0

    # Based on historical data, determine result of this test
    sd_result_log="$( mktemp )"
    if [ "$sd_rc" -eq 0 -a -n "$investigator_config" ]; then
        export sd_section
        export sd_name
        set +e
        set -x
        pass_or_fail.py \
          --config $investigator_config \
          --current-file "$sd_file" 2>&1 | tee "$sd_result_log"
        pof_rc=$?
        set +x
        set -e
        if (( pof_rc == 0 )); then
            sd_result=PASS
        elif (( pof_rc == 1 )); then
            sd_result=FAIL
        else
            sd_result=ERROR
        fi
    else
        sd_result=ERROR
    fi

    # Add result to the status data so it is complete
    status_data.py --status-data-file "$sd_file" --set \
      "result=$sd_result"

    # Upload status data to ElasticSearch
    url="http://$elasticsearch_host:$elasticsearch_port/${elasticsearch_index:-satellite_perf_index}/${elasticsearch_mapping:-_doc}/"
    echo "INFO: POSTing '$sd_file' to '$url'"
    curl --silent \
      -X POST \
      -H 'Content-Type: application/json' \
      --data "@$sd_file" \
      $url |
      python3 -c "import sys, json; obj, pos = json.JSONDecoder().raw_decode(sys.stdin.read()); assert '_shards' in obj and  obj['_shards']['successful'] >= 1 and obj['_shards']['failed'] == 0, 'Failed to upload status data: %s' % obj" \
      || echo "WARNING: Failed to upload status data to ElasticSearch"
    ###status_data.py --status-data-file $sd_file --info

    # Create "results-dashboard-data" data file
    if [[ "$sat_version" == 'stream' ]]; then
        sd_sat_release=stream
    else
        sd_sat_release="$( echo "$sd_sat_ver_short" | awk -F'.' '{print $1"."$2}' )"
    fi
    sd_sat_ver="$sd_sat_ver_short"
    set -x
    jq -n \
      --arg release "$sd_sat_release" \
      --arg version "$sd_sat_ver" \
      --arg date "$sd_start" \
      --arg link "$sd_link" \
      --arg result_id "$sd_run" \
      --arg test "$sd_name" \
      --arg result "$sd_result" \
      '{
        "group": "Core Platforms",
        "product": "Red Hat Satellite",
        "version": $version,
        "release": $release,
        "date": $date,
        "link": $link,
        "result_id": $result_id,
        "test": $test,
        "result": $result,
      }' >"$rdd_file"
    set +x

    # Upload status data to "results-dashboard-data" ElasticSearch
    url="http://${elasticsearch_host}:${elasticsearch_port}/results-dashboard-data/${elasticsearch_mapping:-_doc}/"
    echo "INFO: POSTing results data to '$url'"
    curl --silent \
      -X POST \
      -H 'Content-Type: application/json' \
      --data "@$rdd_file" \
      $url |
      python3 -c "import sys, json; obj, pos = json.JSONDecoder().raw_decode(sys.stdin.read()); assert '_shards' in obj and  obj['_shards']['successful'] >= 1 and obj['_shards']['failed'] == 0, 'Failed to upload status data: %s' % obj" \
      || echo "WARNING: Failed to upload results data to ElasticSearch"

    # Enhance log file
    tmp="$( mktemp )"
    echo "command: $sd_cli" >>"$tmp"
    echo "satellite version: $sd_sat_rpm" >>"$tmp"
    echo "katello version: $sd_kat_rpm" >>"$tmp"
    echo "hostname: $sd_hostname" >>"$tmp"
    if [[ "$sd_result" != 'ERROR' ]]; then
        echo 'result determination log:' >>"$tmp"
        cat "$sd_result_log" >>"$tmp"
    fi
    echo >>"$tmp"
    cat "$sd_log" >>"$tmp"

    # Create junit.xml file
    junit_cli.py --file "$logs/junit.xml" add \
      --suite $sd_section \
      --name "$sd_name" \
      --result $sd_result \
      --out "$tmp" \
      --start $sd_start \
      --end $sd_end
    rm -f "$sd_result_log" "$tmp"

    # Deactivate tools virtualenv
    deactivate

    set +x
    ) &>"$debug_log"
}

function junit_upload() {
    if [[ "$GOLDEN" != 'true' ]]; then
        echo "Build has not set GOLDEN variable, so results won't be uploaded to ReportPortal"
        return 0
    fi

    # Upload junit.xml into ReportPortal for test result investigation

    # Make the file available for Jenkins on the same path every time
    cp $logs/junit.xml latest-junit.xml

    [[ -n $reportportal_host ]] || return 0

    # Activate tools virtualenv
    source venv/bin/activate

    # Determine ReportPortal launch name
    launch_name="${reportportal_launch_name:-default-launch-name}"
    if echo "$launch_name" | grep -q '%sat_ver%'; then
        sat_ver="$( echo "$satellite_rpm" | sed 's/^satellite-//' | sed 's/^\([0-9]\+\.[0-9]\+\).*/\1/' )"
        [[ -n $sat_ver ]] || sat_ver="$( echo "$katello_rpm" | sed 's/^katello-//' | sed 's/^\([0-9]\+\.[0-9]\+\).*/\1/' )"
        launch_name="$( echo "$launch_name" | sed "s/%sat_ver%/$sat_ver/g" )"
    fi
    launch_name="$( echo "$launch_name" | sed 's/[^a-zA-Z0-9._-]/_/g' )"

    # Show content and upload to ReportPortal
    junit_cli.py --file "$logs/junit.xml" print
    junit_cli.py --file "$logs/junit.xml" upload \
      --host $reportportal_host \
      --project $reportportal_project \
      --token $reportportal_token \
      --launch $launch_name \
      --noverify \
      --properties jenkins_build_url=$BUILD_URL run_id=$marker

    # Deactivate tools virtualenv
    deactivate
}

function log() {
    echo "[$( date -u -Iseconds )] $*"
}

function section() {
    name="${1:-default}"
    label="$( echo "$name" | sed 's/[^a-zA-Z0-9_-]/_/g' | sed 's/_\+/_/g' )"

    log "===== $name ====="
    export SECTION=$label
}

function _format_opts() {
    out=''
    while [[ -n $1 ]]; do
        if echo "$1" | grep -q ' '; then
            out_add="\"$1\""
        else
            out_add=$1
        fi
        if [[ -z "$out" ]]; then
            out="$out_add"
        else
            out+=" $out_add"
        fi
        shift
    done
    echo "$out"
}

function c() {
    if $run_lib_dryrun; then
        log 'FAKE command RUN'

        return 0
    fi

    local out="$logs/$1"; shift
    local start="$( date -u +%s )"

    mkdir -p "$logs"
    log "Start '$*' with log in $out"
    eval "$@" &>$out && local rc=$? || local rc=$?

    local end="$( date -u +%s )"
    log "Finish after $(( $end - $start )) seconds with log in $out and exit code $rc"

    (( rc == 0 )) || eval "$@" &>$out.retry

    measurement_add \
      "$@" \
      "$out" \
      "$rc" \
      "$start" \
      "$end" \
      "$(( end - start )).000000" \
      "$katello_rpm" \
      "$satellite_rpm" \
      "$marker"

    return $rc
}

function a() {
    if $run_lib_dryrun; then
        log 'FAKE ansible RUN'

        return 0
    fi

    local out=$logs/$1; shift
    local start="$( date -u +%s )"

    mkdir -p "$logs"
    log "Start 'ansible $opts_adhoc $*' with log in $out"
    ansible $opts_adhoc "$@" &>$out && local rc=$? || local rc=$?

    local end="$( date -u +%s )"
    log "Finish after $(( $end - $start )) seconds with log in $out and exit code $rc"

    # Retry the execution until it succeeds
    if (( rc != 0)); then
        local max_retries=5
        local retry_counter=1
        local retry_rc=$rc
        until (( retry_rc == 0 || retry_counter > max_retries )); do
            ansible $opts_adhoc "$@" &>$out.retry_$retry_counter
            retry_rc=$?
            (( retry_counter++ ))
        done
    fi

    measurement_add \
      "ansible $opts_adhoc $( _format_opts "$@" )" \
      "$out" \
      "$rc" \
      "$start" \
      "$end" \
      "$(( end - start )).000000" \
      "$katello_rpm" \
      "$satellite_rpm" \
      "$marker"

    return $rc
}

function a_out() {
    # Just run the ansible command. No output processing, action logging or measurements
    if $run_lib_dryrun; then
        echo 'FAKE ansible RUN'
    else
        ansible $opts_adhoc "$@"
    fi
}

function ap() {
    if $run_lib_dryrun; then
        log 'FAKE ansible-playbook RUN'

        return 0
    fi

    local out=$logs/$1; shift
    local start="$( date -u +%s )"

    mkdir -p "$logs"
    log "Start 'ANSIBLE_CALLBACKS_ENABLED='ansible.posix.profile_tasks' ansible-playbook $opts_adhoc $*' with log in $out"
    ANSIBLE_CALLBACKS_ENABLED='ansible.posix.profile_tasks' ansible-playbook $opts_adhoc "$@" &>$out && local rc=$? || local rc=$?

    local end="$( date -u +%s )"
    log "Finish after $(( end - start )) seconds with log in $out and exit code $rc"

    # # Retry the execution until it succeeds
    # if (( rc != 0)); then
    #     local max_retries=5
    #     local retry_counter=1
    #     local retry_rc=$rc
    #     until (( retry_rc == 0 || retry_counter > max_retries )); do
    #         ANSIBLE_CALLBACKS_ENABLED='ansible.posix.profile_tasks' ansible-playbook $opts_adhoc "$@" &>$out.retry_$retry_counter
    #         retry_rc=$?
    #         (( retry_counter++ ))
    #     done
    # fi

    measurement_add \
      "ANSIBLE_CALLBACKS_ENABLED='ansible.posix.profile_tasks' ansible-playbook $opts_adhoc $( _format_opts "$@" )" \
      "$out" \
      "$rc" \
      "$start" \
      "$end" \
      "$(( end - start )).000000" \
      "$katello_rpm" \
      "$satellite_rpm" \
      "$marker"

    return $rc
}

function apj() {
    if $run_lib_dryrun; then
        log 'FAKE ansible-playbook RUN'

        return 0
    fi

    local playbook="${@: -1}"
    local test=$1; shift
    local play_out_json="${logs}/${test}.json"
    if [[ -n $profiling_enabled ]] && $profiling_enabled && ( [[ -z $skip_measurement ]] || ! $skip_measurement ); then
        profile=true
    else
        profile=false
    fi

    log "Start 'ANSIBLE_STDOUT_CALLBACK='ansible.posix.json' ansible-playbook $opts_adhoc $*' with JSON log in $play_out_json"

    if $profile; then
        [[ -d "${logs}/profile" ]] || mkdir -p "${logs}/profile"

        # Start gathering BPF profile
        a_out \
          -m ansible.builtin.shell \
          -a "/usr/share/bcc/tools/profile \
            -adf \
            --stack-storage-size 1638400 \
            >'/root/profile/out-${test}.profile-folded'" \
          -B 1800 \
          -P 0 \
          satellite6,capsules >"${logs}/profile/${test}-profiling.log"
    fi

    ANSIBLE_STDOUT_CALLBACK='ansible.posix.json' ansible-playbook $opts_adhoc "$@" >$play_out_json && local rc=$? || local rc=$?

    if $profile; then
        # Kill BPF profile process
        a_out \
          -m ansible.builtin.command \
          -a 'pkill -SIGINT profile' \
          satellite6,capsules >"${logs}/profile/${test}-kill-profiling.log"
    fi

    local play_num_tasks="$( jq '.plays[0].tasks | length // 0' $play_out_json 2>/dev/null )" || play_num_tasks=0
    local start end duration
    if (( play_num_tasks == 1 )); then
        local task_start_z="$( jq -r '.plays[0].tasks[0].task.duration.start // empty' $play_out_json 2>/dev/null )"
        local task_end_z="$( jq -r '.plays[0].tasks[0].task.duration.end // empty' $play_out_json 2>/dev/null )"
        if [[ -n "$task_start_z" && -n "$task_end_z" ]]; then
            start="$( python3 -c "from datetime import datetime; print(datetime.strptime('$task_start_z', '%Y-%m-%dT%H:%M:%S.%fZ').astimezone().isoformat())" )"
            end="$( python3 -c "from datetime import datetime; print(datetime.strptime('$task_end_z', '%Y-%m-%dT%H:%M:%S.%fZ').astimezone().isoformat())" )"
            duration="$( python3 -c "from datetime import datetime; print('{:.6f}'.format((datetime.strptime('$task_end_z', '%Y-%m-%dT%H:%M:%S.%fZ') - datetime.strptime('$task_start_z', '%Y-%m-%dT%H:%M:%S.%fZ')).total_seconds()))" )"
        fi
    fi
    if [[ -z "${start:-}" ]]; then
        local play_start_z="$( jq -r '.plays[-1].play.duration.start // empty' $play_out_json 2>/dev/null )"
        local play_end_z="$( jq -r '.plays[-1].play.duration.end // empty' $play_out_json 2>/dev/null )"
        if [[ -n "$play_start_z" && -n "$play_end_z" ]]; then
            start="$( python3 -c "from datetime import datetime; print(datetime.strptime('$play_start_z', '%Y-%m-%dT%H:%M:%S.%fZ').astimezone().isoformat())" )"
            end="$( python3 -c "from datetime import datetime; print(datetime.strptime('$play_end_z', '%Y-%m-%dT%H:%M:%S.%fZ').astimezone().isoformat())" )"
            duration="$( python3 -c "from datetime import datetime; print('{:.6f}'.format((datetime.strptime('$play_end_z', '%Y-%m-%dT%H:%M:%S.%fZ') - datetime.strptime('$play_start_z', '%Y-%m-%dT%H:%M:%S.%fZ')).total_seconds()))" )"
        fi
    fi
    if [[ -z "${start:-}" ]]; then
        start="$( date -u +%s )"
        end="$start"
        duration="0.000000"
    fi
    # local rc="$( jq '.stats.localhost.failures' $play_out_json )"
    log "Finish after $duration seconds with JSON log in $play_out_json and exit code $rc"

    # Retry the execution until it succeeds
    if (( rc != 0)); then
        # ... unless it's a job invocation
        if [[ "$playbook" != 'playbooks/tests/FAM/job_invocation_create.yaml' ]]; then
            local max_retries=5
            local retry_counter=1
            local retry_rc=$rc
            until (( retry_rc == 0 || retry_counter > max_retries )); do
                ANSIBLE_STDOUT_CALLBACK='ansible.posix.json' ansible-playbook $opts_adhoc "$@" >$play_out_json.retry_$retry_counter
                retry_rc=$?
                (( retry_counter++ ))
            done
        fi
    fi

    measurement_add \
      "ANSIBLE_STDOUT_CALLBACK='ansible.posix.json' ansible-playbook $opts_adhoc $( _format_opts "$@" )" \
      "$play_out_json" \
      "$rc" \
      "$start" \
      "$end" \
      "$duration" \
      "$katello_rpm" \
      "$satellite_rpm" \
      "$marker"

    if $profile; then
        # Convert BPF profile output to image
        a_out \
          -m ansible.builtin.shell \
          -a "flamegraph.pl \
            --minwidth 5 \
            --width 2500 \
            '/root/profile/out-${test}.profile-folded' \
            >'/root/profile/${test}.svg'" \
          satellite6,capsules >"${logs}/profile/${test}-convert2image.log"

        # Fetch BPF profile image
        a_out \
          -m ansible.builtin.fetch \
          -a "src='/root/profile/${test}.svg' \
              dest='${logs}/profile/{{ inventory_hostname }}/' \
              flat=true" \
          satellite6,capsules >"${logs}/profile/${test}-fetch-image.log"
    fi

    return $rc
}

function as() {
    local log_relative=$1; shift

    a "$log_relative" \
      -m ansible.builtin.shell \
      -a "$@" \
      satellite6
}

function s() {
    if $run_lib_dryrun; then
        log 'FAKE SLEEP'
    else
        log "Sleep for $1 seconds"
        sleep $1
    fi
}

function h() {
    local log_relative=$1; shift

    a "$log_relative" \
      -m ansible.builtin.shell \
      -a "hammer $hammer_opts $@" \
      satellite6
}

function h_drop() {
    # Run hammer command as usual, but drop its stdout
    local log_relative=$1; shift

    a "$log_relative" \
      -m ansible.builtin.shell \
      -a "hammer $hammer_opts $@ >/dev/null" \
      satellite6
}

function h_out() {
    # Just run the hammer command via ansible. No output processing, action logging or measurements
    a_out \
      -m ansible.builtin.shell \
      -a "hammer $hammer_opts $@" \
      satellite6
}

function e() {
    # Examine log for specific measure using reg-average.py
    local grepper=$1
    local log=$2
    [[ -n "$grepper" && -n "$log" ]] || return 0
    local log_report="$( echo "$log" | sed "s/\.log$/-$grepper.log/" )"
    local hardened_grepper="$( echo "$grepper" | sed -e 's#\(\[\)#\\\1#' -e 's#\(\]\)#\\\1#' -e 's#\((\)#\\\1#' -e 's#\()\)#\\\1#' )"
    experiment/reg-average.py "$hardened_grepper" "$log" | sed -e 's#\\\(\[\)#\1#' -e 's#\\\(\]\)#\1#' -e 's#\\\((\)#\1#' -e 's#\\\()\)#\1#' &>"$log_report"
    local rc=$?
    if (( rc != 0 )); then
        log "WARNING: No timing data for '$grepper' in $log (reg-average.py rc=$rc)"
        return $rc
    fi
    local started_ts="$( grep '^min in' "$log_report" | tail -n 1 | cut -d ' ' -f 4 )"
    local ended_ts="$( grep '^max in' "$log_report" | tail -n 1 | cut -d ' ' -f 4 )"
    local duration="$( grep "^$hardened_grepper" "$log_report" | tail -n 1 | awk '{print $(NF-4)}' )"
    local passed="$( grep "^$hardened_grepper" "$log_report" | tail -n 1 | awk '{print $(NF-2)}' )"
    local avg_duration="$( grep "^$hardened_grepper" "$log_report" | tail -n 1 | awk '{print $NF}' )"
    log "Examined $log for $grepper: $duration / $passed = $avg_duration (ranging from $started_ts to $ended_ts) and has taken $avg_duration seconds"

    measurement_row \
      "experiment/reg-average.py '$grepper' '$log'" \
      "$log_report" \
      "$rc" \
      "$started_ts" \
      "$ended_ts" \
      "$duration" \
      "$katello_rpm" \
      "$satellite_rpm" \
      "$marker" \
      "results.items.duration=$duration results.items.passed=$passed results.items.avg_duration=$avg_duration results.items.report_rc=$rc"
}

function ej() {
    if $run_lib_dryrun; then
        log 'FAKE ansible-playbook RUN'

        return 0
    fi

    local task_name=$1; shift
    local test=$1; shift
    local play_out_json="${logs}/${test}.json"
    local play_out_json_prefix="$( echo $play_out_json | cut -d'.' -f1 )"
    local tasks_out_json="${play_out_json_prefix}-${task_name}.json"

    jq --arg TASK_NAME "$task_name" \
      '.plays[0].tasks[] | select(.task.name==$TASK_NAME and (.hosts.localhost.skipped != null and .hosts.localhost.skipped | not)) | .task' \
      $play_out_json >$tasks_out_json

    local aggr_num_tasks="$( jq -s 'length' $tasks_out_json )"

    if (( aggr_num_tasks == 0 )); then
        log "WARNING: No matching tasks found for '$task_name' in $play_out_json"
        return 1
    fi

    # Single python3 call: compute total duration from all start/end pairs + timezone conversion
    local ej_times
    ej_times="$( jq -s '[.[] | select(.duration.start != null and .duration.end != null) | .duration.start + "|" + .duration.end] | join("\n")' -r $tasks_out_json | \
      python3 -c "
import sys
from datetime import datetime

def parse(s):
    for fmt in ('%Y-%m-%dT%H:%M:%S.%f%z', '%Y-%m-%dT%H:%M:%S.%fZ', '%Y-%m-%dT%H:%M:%S%z', '%Y-%m-%dT%H:%M:%SZ'):
        try: return datetime.strptime(s, fmt)
        except ValueError: pass
    raise ValueError(f'Cannot parse: {s}')

pairs = [(parse(s), parse(e)) for line in sys.stdin if line.strip() for s, e in [line.strip().split('|')]]
if not pairs:
    print('0.000000|0.000000||')
    sys.exit(0)
total = sum((e - s).total_seconds() for s, e in pairs)
n = len(pairs)
first_local = min(s for s, _ in pairs).astimezone().isoformat()
last_local = max(e for _, e in pairs).astimezone().isoformat()
print(f'{total:.6f}|{total/n:.6f}|{first_local}|{last_local}')
" )"

    local aggregated_task_duration="$( echo "$ej_times" | cut -d'|' -f1 )"
    local average_task_duration="$( echo "$ej_times" | cut -d'|' -f2 )"
    local first_task_start="$( echo "$ej_times" | cut -d'|' -f3 )"
    local last_task_end="$( echo "$ej_times" | cut -d'|' -f4 )"
    local rc=0
    log "Examined $tasks_out_json for $task_name: $aggregated_task_duration / $aggr_num_tasks = $average_task_duration (ranging from $first_task_start to $last_task_end) and has taken $average_task_duration seconds"

    measurement_add \
      "experiment/reg-average.py '$task_name' '$play_out_json'" \
      "$tasks_out_json" \
      "$rc" \
      "$first_task_start" \
      "$last_task_end" \
      "$aggregated_task_duration" \
      "$katello_rpm" \
      "$satellite_rpm" \
      "$marker" \
      "results.items.duration=$aggregated_task_duration results.items.passed=$aggr_num_tasks results.items.avg_duration=$average_task_duration results.items.report_rc=$rc"

    return $rc
}

function _resolve_satellite_host() {
    if [[ -z "$_cached_satellite_host" ]]; then
        _cached_satellite_host="$( ansible $opts_adhoc \
          --list-hosts \
          satellite6 2>/dev/null |
          tail -n 1 | sed -e 's/^\s\+//' -e 's/\s\+$//' -e 's/^ *//' )"
    fi
    echo "$_cached_satellite_host"
}

function _resolve_satellite_creds() {
    if [[ -z "$_cached_satellite_creds" ]]; then
        _cached_satellite_creds="$( ansible $opts_adhoc \
          -m ansible.builtin.debug \
          -a "msg={{ sat_user }}:{{ sat_pass }}" \
          satellite6 2>/dev/null |
          grep '"msg":' | cut -d '"' -f 4)"
    fi
    echo "$_cached_satellite_creds"
}

function _foreman_task_api() {
    # Query Foreman Tasks API for a task by ID.  Returns the JSON object.
    local task_id=$1
    local satellite_host="$( _resolve_satellite_host )"
    [[ -n $satellite_host ]] || return 2
    local satellite_creds="$( _resolve_satellite_creds )"
    [[ -n $satellite_creds ]] || return 2

    curl --silent --insecure \
      -u "$satellite_creds" \
      -X GET \
      -H 'Accept: application/json' \
      --max-time 30 \
      "https://${satellite_host}/foreman_tasks/api/tasks/${task_id}"
}

function ejt() {
    # Query the Foreman Tasks API for definitive server-side duration.
    # Extracts the task ID from the launch task response, then queries
    # GET /foreman_tasks/api/tasks/{id} directly.
    # Usage: ejt <launch_task_name> <wait_task_name> <test>
    local launch_task=$1; shift
    local wait_task=$1; shift
    local test=$1; shift
    local play_out_json="${logs}/${test}.json"

    # Extract the Foreman task ID from the launch task (uri POST → json.id)
    local task_id
    task_id="$( jq -r --arg TASK_NAME "$launch_task" \
      '.plays[0].tasks[] | select(.task.name==$TASK_NAME) | .hosts.localhost.json.id // empty' \
      "$play_out_json" )"

    # Fallback: try wait_for_task output if launch task didn't embed json.id
    if [[ -z $task_id || $task_id == "null" ]]; then
        task_id="$( jq -r --arg TASK_NAME "$wait_task" \
          '.plays[0].tasks[] | select(.task.name==$TASK_NAME) | .hosts.localhost.task.id // .hosts.localhost.id // empty' \
          "$play_out_json" )"
    fi

    if [[ -z $task_id || $task_id == "null" ]]; then
        log "WARNING: Could not extract Foreman task ID from '$launch_task' or '$wait_task' in $play_out_json"
        return 1
    fi

    # Query Foreman Tasks API for the definitive server-side timing
    local task_json
    task_json="$( _foreman_task_api "$task_id" )"

    if [[ -z $task_json || $task_json == "null" ]]; then
        log "WARNING: Foreman Tasks API returned empty for task $task_id"
        return 1
    fi

    local started ended duration result
    started="$( echo "$task_json" | jq -r '.started_at // empty' )"
    ended="$( echo "$task_json" | jq -r '.ended_at // empty' )"
    result="$( echo "$task_json" | jq -r '.result // empty' )"
    duration="$( python3 -c "
from datetime import datetime
s = datetime.fromisoformat('$started')
e = datetime.fromisoformat('$ended')
print(f'{(e - s).total_seconds():.3f}')
" 2>/dev/null )"

    if [[ -z $duration ]]; then
        log "WARNING: Could not compute duration for task $task_id (started=$started ended=$ended)"
        return 1
    fi

    log "Examined task $task_id ($launch_task): duration=${duration}s result=$result (from $started to $ended)"

    local started_ts ended_ts
    started_ts="$( python3 -c "from datetime import datetime; print(datetime.fromisoformat('$started').astimezone().isoformat())" 2>/dev/null || echo "$started" )"
    ended_ts="$( python3 -c "from datetime import datetime; print(datetime.fromisoformat('$ended').astimezone().isoformat())" 2>/dev/null || echo "$ended" )"

    measurement_add \
      "ejt '$launch_task' '$wait_task' '$test'" \
      "$play_out_json" \
      "0" \
      "$started_ts" \
      "$ended_ts" \
      "$duration" \
      "$katello_rpm" \
      "$satellite_rpm" \
      "$marker" \
      "results.items.duration=$duration results.items.task_id=$task_id results.items.result=$result"
}

# Examine JSON role
function ejr() {
    if $run_lib_dryrun; then
        log 'FAKE ansible-playbook RUN'

        return 0
    fi

    local test=$1; shift
    local play_out_json="${logs}/${test}.json"
    local play_out_json_prefix="$( echo $play_out_json | cut -d'.' -f1 )"
    local tasks_out_json="${play_out_json_prefix}-Tasks.json"

    jq \
      '.plays[0].tasks[] | select(.hosts.localhost.skipped != null and .hosts.localhost.skipped | not) | .task' \
      $play_out_json >$tasks_out_json

    task_ids="$( jq -r '.id' $tasks_out_json )"

    local aggr_num_tasks=0
    local aggregated_task_duration=0
    for task_id in $task_ids; do
        # 'ansible.posix.json' returns datetimes by default ending in 'Z' and without timezone information, so we need to transform it for OPL consumption
        local task_start_z="$( jq --arg TASK_ID "$task_id" \
          'select(.id==$TASK_ID) | .duration.start' \
          $tasks_out_json )"
        local task_end_z="$( jq --arg TASK_ID "$task_id" \
          'select(.id==$TASK_ID) | .duration.end' \
          $tasks_out_json )"
        local task_start="$( python3 -c "from datetime import datetime; print(datetime.strptime($task_start_z, '%Y-%m-%dT%H:%M:%S.%fZ').astimezone().isoformat())" )"
        local task_end="$( python3 -c "from datetime import datetime; print(datetime.strptime($task_end_z, '%Y-%m-%dT%H:%M:%S.%fZ').astimezone().isoformat())" )"
        local task_duration="$( python3 -c "from datetime import datetime; print((datetime.strptime($task_end_z, '%Y-%m-%dT%H:%M:%S.%fZ') - datetime.strptime($task_start_z, '%Y-%m-%dT%H:%M:%S.%fZ')).total_seconds())" )"
        if (( aggr_num_tasks == 0 )); then
            local first_task_start=$task_start
        fi
        local last_task_end=$task_end
        local aggregated_task_duration="$( python3 -c "print('{:.6f}'.format($aggregated_task_duration + $task_duration))" )"
        (( aggr_num_tasks++ ))
    done
    local average_task_duration="$( python3 -c "print('{:.6f}'.format($aggregated_task_duration / $aggr_num_tasks))" )"
    local rc="$( jq '.stats.localhost.failures' $play_out_json )"
    log "Examined $tasks_out_json for Tasks: $aggregated_task_duration / $aggr_num_tasks = $average_task_duration (ranging from $first_task_start to $last_task_end) and has taken $average_task_duration seconds"

    measurement_add \
      "experiment/reg-average.py 'Tasks' '$play_out_json'" \
      "$tasks_out_json" \
      "$rc" \
      "$first_task_start" \
      "$last_task_end" \
      "$aggregated_task_duration" \
      "$katello_rpm" \
      "$satellite_rpm" \
      "$marker" \
      "results.items.duration=$aggregated_task_duration results.items.passed=$aggr_num_tasks results.items.avg_duration=$average_task_duration results.items.report_rc=$rc"

    return $rc
}

function ejji() {
    local task_name=GetForemanTaskResourceInfo
    local test=$1; shift
    local play_out_json="${logs}/${test}.json"
    local play_out_json_prefix="$( echo "$play_out_json" | cut -d'.' -f1 )"
    local task_resources_out_json="${play_out_json_prefix}-${task_name}.json"

    jq --arg TASK_NAME "$task_name" \
      '.plays[0].tasks[] | select(.task.name==$TASK_NAME) | .hosts.localhost.resources[0]' \
      "$play_out_json" >"$task_resources_out_json"

    task_id="$( jq -r '.id' "$task_resources_out_json" )"
    duration="$( jq -r '.duration' "$task_resources_out_json" )"
    cancelled="$( jq -r '.output.cancelled_count' "$task_resources_out_json" )"
    failed="$( jq -r '.output.failed_count' "$task_resources_out_json" )"
    pending="$( jq -r '.output.pending_count' "$task_resources_out_json" )"
    success="$( jq -r '.output.success_count' "$task_resources_out_json" )"
    total="$( jq -r '.output.total_count' "$task_resources_out_json" )"

    echo "Examined task $task_id: $success / $total successful executions ($failed failed / $cancelled cancelled / $pending pending) and has taken $duration seconds"
}

function task_examine() {
    # Show task duration without outliners
    local log=$1
    local task_id=$2
    [[ -n $task_id ]] || return 1
    local command="${3:-N/A}"
    local timeout="${4:-30}"
    local satellite_host="$( _resolve_satellite_host )"
    [[ -n $satellite_host ]] || return 2
    local log_report="$( echo "$log" | sed 's/\.log$/-duration.log/' )"

    scripts/get-task-fuzzy-duration.py \
      --hostname $satellite_host \
      --task-id $task_id \
      --timeout $timeout \
      --percentage 0 \
      --output status-data \
      &>${log_report}
    local rc=$?

    if (( rc == 0 )); then
        started="$( awk -F'"' '/^results.tasks.start=/ {printf ("%s", $2)}' $log_report )"
        started_ts="$( python3 -c "from datetime import datetime; print(int(datetime.fromisoformat('$started').timestamp()))" )"
        ended="$( awk -F'"' '/^results.tasks.end=/ {printf ("%s", $2)}' $log_report )"
        ended_ts="$( python3 -c "from datetime import datetime; print(int(datetime.fromisoformat('$ended').timestamp()))" )"
        duration="$( awk -F'"' '/^results.tasks.duration=/ {printf ("%.0f", $2)}' $log_report )"
        head_tail_perc="$( awk -F'"' '/^results.tasks.percentage_removed=/ {printf ("%.2f", $2)}' $log_report )"
        log "Examined task $task_id and it has $head_tail_perc % of head/tail (ranging from $started_ts to $ended_ts) and has taken $duration seconds"

        measurement_add \
          "$command" \
          "$log_report" \
          "$rc" \
          "$started_ts" \
          "$ended_ts" \
          "$duration" \
          "$katello_version" \
          "$satellite_version" \
          "$marker" \
          "$( grep '^results.tasks.[a-zA-Z0-9_]*="[^"]*"$' $log_report )"
        return 0
    else
        log "There were errors examining the task $task_id. Please check $log and $log_report log files"
        return 1
    fi
}

function t() {
    # Parse task ID from the log and examine the task
    local log=$1
    local task_id="$( extract_task "$log" )"
    [[ -n $task_id ]] || return 1

    task_examine "$log" "$task_id" "Investigating task $task_id"
}

function j() {
    # Parse job invocation ID from the log, get parent task ID and examine it
    local log=$1
    local job_invocation_id="$( extract_job_invocation "$log" )"
    [[ -n $job_invocation_id ]] || return 1
    local satellite_host="$( _resolve_satellite_host )"
    [[ -n $satellite_host ]] || return 2
    local satellite_creds="$( _resolve_satellite_creds )"
    [[ -n $satellite_creds ]] || return 2
    local task_id="$( curl --silent --insecure \
      -u "$satellite_creds" \
      -X GET \
      -H 'Accept: application/json' \
      -H 'Content-Type: application/json' \
      --max-time 30 \
      "https://$satellite_host/api/job_invocations?search=id=$job_invocation_id" |
      python3 -c 'import json, sys; print(json.load(sys.stdin)["results"][0]["dynflow_task"]["id"])' )"

    task_examine "$log" "$task_id" "Investigating job invocation $job_invocation_id (task $task_id)"
}

function jsr() {
    # Parse job invocation ID from the log and show its execution success ratio
    local log=$1
    local timeout="${2:-30}"
    local job_invocation_id="$( extract_job_invocation "$log" )"
    [[ -n $job_invocation_id ]] || return 1
    local satellite_host="$( _resolve_satellite_host )"
    [[ -n $satellite_host ]] || return 2
    local satellite_creds="$( _resolve_satellite_creds )"
    [[ -n $satellite_creds ]] || return 2
    local satellite_user="$( echo "$satellite_creds" | cut -d':' -f1 )"
    local satellite_pass="$( echo "$satellite_creds" | cut -d':' -f2 )"

    scripts/wait_for_job.py \
      --hostname $satellite_host \
      --username $satellite_user \
      --password $satellite_pass \
      --job-id $job_invocation_id \
      --timeout $timeout

    return 0
}

function extract_task() {
    # Take log with hammer run log and extract task ID from it. Do not return
    # anything if more task IDs are found or in case of any other error.
    log=$1
    candidates="$( grep '^Task [0-9a-zA-Z-]\+ running' $log | cut -d ' ' -f 2 | uniq )"
    # Only print if we have exactly one task ID
    if (( "$( echo "$candidates" | wc -l | sed 's/^ *//' )" == 1 )); then
        echo "$candidates"
        return 0
    fi
    return 1
}

function extract_job_invocation() {
    # Take log with hammer job-invocation create --async output and extract
    # job invocation ID from it. Do not return anything if more IDs are found
    # or in case of any other error.
    log=$1
    candidates="$( grep '^Job invocation [0-9]\+ created' $log | cut -d ' ' -f 3 | uniq )"
    # Only print if we have exactly one job invocation ID
    if (( "$( echo "$candidates" | wc -l | sed 's/^ *//' )" == 1 )); then
        echo "$candidates"
        return 0
    fi
    return 1
}

function table_row() {
    # Format row for results table with average duration
    local identifier="/$( echo "$1" | sed 's/\./\./g' ),"
    local description=$2
    local grepper=$3
    export IFS=$'\n'
    local count=0
    local sum=0
    local note=''
    for row in $( grep "$identifier" $logs/measurement.log ); do
        local rc="$( echo "$row" | measurement_row_field 3 )"
        if (( rc != 0 )); then
            echo "ERROR: Row '$row' have non-zero return code. Not considering it when counting duration :-(" >&2
            continue
        fi
        if [[ -n "$grepper" ]]; then
            local log="$( echo "$row" | measurement_row_field 2 )"
            local out="$( experiment/reg-average.py "$grepper" "$log" 2>/dev/null | grep "^$grepper in " | tail -n 1 )"
            local passed="$( echo "$out" | cut -d ' ' -f 6 )"
            [[ -n $note ]] || note='Number of passed:'
            local note="$note $passed"
            local diff="$( echo "$out" | cut -d ' ' -f 8 )"
            if [[ -n "$diff" ]]; then
                (( sum += diff ))
                (( count++ ))
            fi
        else
            local start="$( echo "$row" | measurement_row_field 4 )"
            local end="$( echo "$row"| measurement_row_field 5 )"
            (( sum += end - start ))
            (( count++ ))
        fi
    done
    if (( count == 0 )); then
        local avg='N/A'
    else
        local avg="$( echo "scale=2; $sum / $count" | bc )"
    fi
    echo -e "$description\t$avg\t$note"
}

organization="$(get_inventory_var foreman_organization)"

# Create logs dir if it doesn't exist
if [[ ! -d "$logs" ]]; then
    mkdir -p "$logs"
    log "Logging into '$logs' directory"
fi

# Load section function libraries if present
_run_library_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[[ -f "${_run_library_dir}/lib/fam.sh" ]] && source "${_run_library_dir}/lib/fam.sh"
[[ -f "${_run_library_dir}/lib/hammer.sh" ]] && source "${_run_library_dir}/lib/hammer.sh"
unset _run_library_dir

check_env() {
    section 'Checking environment'
    # Initial version sanity check
    for rel in $rels; do
        case "$rel" in
        rhel[7-9] | rhel10)
            continue
            ;;
        *)
            echo "Wrong release: $rel!!!" && exit
            ;;
        esac
    done # for rel in $rels

    generic_environment_check "$@"
    # unset skip_measurement
    # set +e
} # check_env
