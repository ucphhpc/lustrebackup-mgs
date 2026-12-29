#!/bin/bash
# -*- coding: utf-8 -*-
#
# --- BEGIN_HEADER ---
#
# lustre_obj2zfs - lustre object id to zfs object id
# Copyright (C) 2020-2026  The lustrebackup-mgs Project by the Science HPC Center at UCPH
#
# This file is part of lustrebackup-mgs.
#
# lustrebackup-mgs is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation; either version 2 of the License, or
# (at your option) any later version.
#
# lustrebackup-mgs is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with this program; if not, write to the Free Software
# Foundation, Inc., 51 Franklin Street, Fifth Floor, Boston, MA  02110-1301, USA.
#
# -- END_HEADER ---
#

# Resolve zfs object id from lustre object id (oid)
# oid is obtained on the client using:
# lfs getstripe --yaml -> l_fid -> f_seq:f_oid:f_ver ->
# oid = (f_seq & 0xffff) << 32 | f_oid

declare -r __scriptname__="$0"
declare __fsname__=""
declare __mdt__=""
declare __snapname__=""
declare __ost_idx__=""
declare __oid__=""
declare __fill_cache__=0
declare __zdb__="zdb"
# Results from zdb are cached here, with:
# - one file for each OST with root_obj, seq_obj, map_size and d_objs,
#   as they are the same for all objects on an OST
# - one file for each bucket directory with the zfs object of each oid in it.
#   Only for snapshots, as the directories of a live OST change all the time
declare -r __cache_dir__="/usr/local/tmp"

# Load lustre zdb helper functions
source /usr/local/lib/lustre_zdb.sh

usage () {
    # Usage help
    echo "Usage: $__scriptname__ [OPTIONS]" >&2
    echo "Where OPTIONS include:" >&2
    echo "-F        Lustre FS name" >&2
    echo "-M        Lustre MDT name" >&2
    echo "-S        Lustre snapshot name" >&2
    echo "-i        Lustre ost index (l_ost_idx)" >&2
    echo "          (lfs getstripe --yaml -> l_ost_idx)" >&2
    echo "-o        Lustre object oid" >&2
    echo "          lfs getstripe --yaml -> l_fid ->  f_seq:f_oid:f_ver" >&2
    echo "          oid = (f_seq & 0xffff) << 32 | f_oid" >&2
    echo "-C        Fill the cache for all OSTs and exit (only needs -F and -M)" >&2
}

parse_input() {
    # Parse and check command line options
    local opt="" value="" OPTIND=1
    while getopts hCF:M:S:i:o: opt; do
        # Strip quotes
        value=${OPTARG//[\"\']/}
        case "$opt" in
            h)      usage
                    exit 0;;
            C)      __fill_cache__=1;;
            F)      __fsname__=$value;;
            M)      __mdt__=$value;;
            S)      __snapname__=$value;;
            i)      __ost_idx__=$value;;
            o)      __oid__=$value;;
            *)      # unknown flag
                    usage
                    exit 1;;
        esac
    done

    # -F and -M are always required
    if [[ -z "$__fsname__" || -z "$__mdt__" ]]; then
        usage
        exit 1
    fi
    # -i and -o are required to look up an object
    if [[ "$__fill_cache__" -eq 0 \
        && ( -z "$__ost_idx__" || -z "$__oid__" ) ]]; then
        usage
        exit 1
    fi
}


# ============================================================
# Check if OST is active in the currendt MDS
# ============================================================
is_active_ost() {
    local fsname=$1
    local mdt=$2
    local ost_name=$3
    local res=0
    local active=""
    active=$(lctl get_param osp.${fsname}-${ost_name}-osc-${mdt}.active 2>/dev/null \
            | awk -F'active=' '{print $2}')
    res=$?
    if [[ "$res" -eq 0 && "$active" -eq 0 ]]; then
        res=1
    fi
    return $res
}

# ============================================================
# Resolve OSS IP from OST index using osp on MDS
# ============================================================
get_oss_ip() {
    local fsname=$1
    local mdt=$2
    local ost_name=$3

    lctl get_param osp.${__fsname__}-${ost_name}-osc-${mdt}.import \
        | grep current_connection \
        | awk '{print $2}' \
        | cut -d@ -f1 \
        | head -1
    ret=$?

    return $ret
}

# ============================================================
# Resolve ZFS dataset from OSS and OST index using OSPx on MDS
# ============================================================
get_ost_dataset() {
    local oss_ipaddr=$1
    local fsname=$2
    local ost_name=$3

    ssh ${oss_ipaddr} \
        "lctl get_param osd-zfs.${fsname}-${ost_name}.mntdev \
        | awk -F'.mntdev=' '{print \$2}'"
    ret=$?

    return $ret
}

# ============================================================
# Get the path of the cache file for an OST
# ============================================================
get_cache_file() {
    local fsname=$1
    local mdt=$2
    local ost_name=$3

    echo "${__cache_dir__}/lustre_obj2zfs.${fsname}-${mdt}-${ost_name}.cache"
}

# ============================================================
# Resolve guid of an OST dataset, and snap_guid if it's a snapshot
# They tell if a cache file belongs to the dataset or snapshot
# NOTE: The values are set in the calling function
# ============================================================
resolve_guids() {
    local oss_ipaddr=$1
    local dataset=$2
    local names=${dataset%@*}
    local name="" value=""

    # Snapshots have their own guid
    [[ "${dataset}" == *@* ]] && names+=" ${dataset}"
    while read -r name value; do
        case "$name" in
            *@*)    snap_guid=$value;;
            *)      guid=$value;;
        esac
    done <<< "$(ssh ${oss_ipaddr} "zfs get -H -o name,value guid ${names}")"
}

# ============================================================
# Read the lines with the given keys from a cache file
# Fails if the file is incomplete or belongs to another guid
# ============================================================
read_cache_file() {
    local cache_file=$1
    local guid=$2
    local keys=$3
    local lines=""

    [[ "${guid}" =~ ^[0-9]+$ ]] || return 1

    # Only trust a file written by the user running this script
    if [ ! -f "${cache_file}" ] || [ ! -O "${cache_file}" ]; then
        return 1
    fi

    # Read the file only once, as it may be replaced at any time
    lines=$(grep -E "^(guid|${keys}|end): " "${cache_file}")

    # The guid is on both the first and the last line. It's different if the
    # OST was reformatted or replaced, or if the file is for another snapshot
    if [ "${lines%%$'\n'*}" != "guid: ${guid}" ] \
        || [ "${lines##*$'\n'}" != "end: ${guid}" ]; then
        return 1
    fi
    echo "${lines}"

    return 0
}

# ============================================================
# Write the output of a command to a cache file
# ============================================================
write_cache_file() {
    local cache_file=$1
    local guid=$2
    local tmp_file=""
    shift 2

    [[ "${guid}" =~ ^[0-9]+$ ]] || return 1
    mkdir -p "${__cache_dir__}" || return 1

    # Write to a temporary file and rename it, as several instances
    # of this script may run at the same time
    tmp_file=$(mktemp "${cache_file}.XXXXXX") || return 1
    # Lists can be large, so don't leave one behind if the script is stopped
    trap "rm -f '${tmp_file}'" EXIT
    if echo "guid: ${guid}" > "${tmp_file}" \
        && "${@}" >> "${tmp_file}" \
        && echo "end: ${guid}" >> "${tmp_file}" \
        && mv -f "${tmp_file}" "${cache_file}"; then
        return 0
    fi
    rm -f "${tmp_file}"

    return 1
}

# ============================================================
# Check that root_obj, seq_obj, map_size and d_objs are all numbers,
# and that d_objs has one for each bucket
# ============================================================
is_valid_ost_objs() {
    [[ "${root_obj} ${seq_obj} ${map_size} ${d_objs}" \
        =~ ^[1-9][0-9]*(\ [1-9][0-9]*)+$ ]] \
        && [ "$(wc -w <<< "${d_objs}")" -eq "${map_size}" ]
}

# ============================================================
# Read root_obj, seq_obj, map_size and d_objs from the cache file
# NOTE: The values are set in the calling function
# ============================================================
read_ost_cache() {
    local cache_file=$1
    local guid=$2
    local lines="" key="" value=""

    lines=$(read_cache_file "${cache_file}" "${guid}" \
        "root_obj|seq_obj|map_size|d_objs") || return 1
    while IFS=': ' read -r key value; do
        case "$key" in
            root_obj)   root_obj=$value;;
            seq_obj)    seq_obj=$value;;
            map_size)   map_size=$value;;
            d_objs)     d_objs=$value;;
        esac
    done <<< "${lines}"

    is_valid_ost_objs
}

# ============================================================
# Write root_obj, seq_obj, map_size and d_objs to the cache file
# ============================================================
write_ost_cache() {
    local cache_file=$1
    local guid=$2

    write_cache_file "${cache_file}" "${guid}" \
        printf '%s: %s\n' \
            root_obj "${root_obj}" \
            seq_obj "${seq_obj}" \
            map_size "${map_size}" \
            d_objs "${d_objs}"
}

# ============================================================
# Read zfs_obj from the cached list of a bucket directory
# NOTE: The value is set in the calling function
# ============================================================
read_bucket_cache() {
    local cache_file=$1
    local guid=$2
    local fid_oid_int=$3
    local lines="" value=""

    lines=$(read_cache_file "${cache_file}" "${guid}" "${fid_oid_int}") || return 1
    value=$(awk -v key="${fid_oid_int}:" '$1 == key {print $2}' <<< "${lines}")
    [[ "${value}" =~ ^[1-9][0-9]*$ ]] && zfs_obj=${value}
}

# ============================================================
# Write the list of a bucket directory to the cache file
# ============================================================
write_bucket_cache() {
    local oss_ipaddr=$1
    local dataset=$2
    local d_obj=$3
    local cache_file=$4
    local guid=$5

    # Without pipefail a list cut short by a zdb error would look complete
    zdb_cmd="set -o pipefail; $__zdb__ -dddd ${dataset} ${d_obj} \
        | awk '/^\t\t[0-9]+ = .*\\)\$/{print \$1\": \"\$3}'"
    write_cache_file "${cache_file}" "${guid}" ssh ${oss_ipaddr} "${zdb_cmd}"
}

# ============================================================
# Resolve root_obj, seq_obj, map_size and d_objs with zdb
# NOTE: The values are set in the calling function
# ============================================================
resolve_ost_objs() {
    local oss_ipaddr=$1
    local dataset=$2
    local O_obj=""

    # ZFS master node is always object 1 — contains filesystem-level metadata
    # including a pointer to the root directory object via the ROOT key
    zdb_cmd="$__zdb__ -dddd ${dataset} 1 | awk '/ROOT =/{print \$3}'"
    root_obj=$(ssh ${oss_ipaddr} "${zdb_cmd}")
    ret=$?
    if [ "$ret" -ne 0 ] || [ -z "${root_obj}" ]; then
        echo "resolve_ost_objs: oss_ipaddr: ${oss_ipaddr}: error: ${zdb_cmd} -> ret: $ret, root_obj: ${root_obj}" >&2
        [ "$ret" -eq 0 ] && ret=1
        return $ret
    fi
    echo "root_obj: ${root_obj}"

    # The root directory object contains all top-level Lustre structures
    # created at mkfs time — CONFIGS, oi.* OI shards, O (object store),
    # LFSCK, seq_srv etc. We look up the "O" key to find the object store root
    zdb_cmd="$__zdb__ -dddd ${dataset} ${root_obj} | awk '/^\t\tO =/{print \$3}'"
    O_obj=$(ssh ${oss_ipaddr} "${zdb_cmd}")
    ret=$?
    if [ "$ret" -ne 0 ] || [ -z "${O_obj}" ]; then
        echo "resolve_ost_objs: oss_ipaddr: ${oss_ipaddr}: error: ${zdb_cmd} -> ret: $ret, O_obj: ${O_obj}" >&2
        [ "$ret" -eq 0 ] && ret=1
        return $ret
    fi
    echo "O_obj: ${O_obj}"

    # The object store root contains one subdirectory per FID sequence group
    # IDIF sequences (OST data objects) always map to a directory named "0"
    # regardless of the actual sequence value or OST index
    zdb_cmd="$__zdb__ -dddd ${dataset} ${O_obj} | awk '/^\t\t0 =/{print \$3}'"
    seq_obj=$(ssh ${oss_ipaddr} "${zdb_cmd}")
    ret=$?
    if [ "$ret" -ne 0 ] || [ -z "${seq_obj}" ]; then
        echo "resolve_ost_objs: oss_ipaddr: ${oss_ipaddr}: error: ${zdb_cmd} -> ret: $ret, seq_obj: ${seq_obj}" >&2
        [ "$ret" -eq 0 ] && ret=1
        return $ret
    fi
    echo "seq_obj: ${seq_obj}"

    # The IDIF sequence directory contains OSD_OST_MAP_SIZE hash bucket
    # subdirectories named d0..d<OSD_OST_MAP_SIZE-1>
    # Each bucket directory is a ZAP named d<bucket> containing the
    # object id to ZFS dnode mappings for all objects in that bucket
    # We list the object numbers of the d* directories in bucket order,
    # and count them to derive the actual map size
    zdb_cmd="$__zdb__ -dddd ${dataset} ${seq_obj} \
        | awk '/^\t\td[0-9]+ = .*\\)\$/{d[substr(\$1, 2)] = \$3; n++} \
               END{for (i = 0; i < n; i++) printf \"%s%s\", (i ? \" \" : \"\"), d[i]}'"
    d_objs=$(ssh ${oss_ipaddr} "${zdb_cmd}")
    ret=$?
    map_size=$(wc -w <<< "${d_objs}")
    if [ "$ret" -ne 0 ] || ! is_valid_ost_objs; then
        echo "resolve_ost_objs: oss_ipaddr: ${oss_ipaddr}: error: ${zdb_cmd} -> ret: $ret, d_objs: ${d_objs}" >&2
        [ "$ret" -eq 0 ] && ret=1
        return $ret
    fi
    echo "map_size: ${map_size}"

    return 0
}

# ============================================================
# FID -> ZFS object id resolver
# ============================================================
fid_to_zfs_obj() {
    local oss_ipaddr=$1
    local dataset=$2
    local fid_oid=$3
    local cache_file=$4
    local fid_oid_int=$(printf '%d' ${fid_oid})
    local guid="" snap_guid=""
    local root_obj="" seq_obj="" map_size="" d_objs="" d_obj="" zfs_obj=""

    if [ -z "${fid_oid_int}" ] || [ -z "${dataset}" ]; then
        echo "fid_to_zfs_obj: error: uninitialized variable" >&2
        return 1
    fi

    resolve_guids ${oss_ipaddr} ${dataset}
    if read_ost_cache "${cache_file}" "${guid}"; then
        echo "fid_to_zfs_obj: using cache: ${cache_file}" >&2
        echo "root_obj: ${root_obj}"
        echo "seq_obj: ${seq_obj}"
        echo "map_size: ${map_size}"
    else
        resolve_ost_objs ${oss_ipaddr} ${dataset} || return $?
        write_ost_cache "${cache_file}" "${guid}" \
            || echo "fid_to_zfs_obj: warning: cache not written: ${cache_file}" >&2
    fi

    # Hash the decimal object id into a bucket using modulo
    # mirrors osd_get_idx_for_ost_obj() in osd-zfs/osd_oi.c:
    # b = id % OSD_OST_MAP_SIZE
    local bucket=$((fid_oid_int % map_size))
    echo "bucket: ${bucket}"

    # d_objs has the object number of each bucket directory in bucket order
    local d_list=(${d_objs})
    d_obj=${d_list[$bucket]}
    echo "d_obj: ${d_obj}"

    # Look up the decimal object id in the bucket directory ZAP
    # The value is the actual ZFS dnode object number which can be
    # passed to $__zdb__ -ddddd to inspect block pointers and birth txg values
    local bucket_file="${cache_file%.cache}-d${bucket}.cache"
    if read_bucket_cache "${bucket_file}" "${snap_guid}" "${fid_oid_int}"; then
        echo "fid_to_zfs_obj: using cache: ${bucket_file}" >&2
    elif [ -n "${snap_guid}" ]; then
        # List the whole bucket, so other objects in it can be looked up without zdb
        write_bucket_cache ${oss_ipaddr} ${dataset} ${d_obj} "${bucket_file}" "${snap_guid}" \
            || echo "fid_to_zfs_obj: warning: cache not written: ${bucket_file}" >&2
        read_bucket_cache "${bucket_file}" "${snap_guid}" "${fid_oid_int}"
    fi
    if [ -z "${zfs_obj}" ]; then
        # Not a snapshot, or not found in the list
        # Match the whole line, as it's cut short if zdb is killed
        zdb_cmd="$__zdb__ -dddd ${dataset} ${d_obj} \
            | awk '/^\t\t${fid_oid_int} = .*\\)\$/{print \$3}'"
        zfs_obj=$(ssh ${oss_ipaddr} "${zdb_cmd}")
        ret=$?
        if [ "$ret" -ne 0 ] || [ -z "${zfs_obj}" ]; then
            echo "fid_to_zfs_obj: oss_ipaddr: ${oss_ipaddr}: error: ${zdb_cmd} -> ret: $ret, zfs_obj: ${zfs_obj}" >&2
            [ "$ret" -eq 0 ] && ret=1
            return $ret
        fi
    fi
    echo "zfs_obj: ${zfs_obj}"

    return 0
}

# ============================================================
# Write the cache file for one OST, if it isn't up to date
# ============================================================
cache_ost() {
    local fsname=$1
    local mdt=$2
    local ost_name=$3
    local oss_ipaddr="" dataset="" cache_file="" guid=""
    local root_obj="" seq_obj="" map_size="" d_objs=""

    oss_ipaddr=$(get_oss_ip ${fsname} ${mdt} ${ost_name})
    if [ -z "${oss_ipaddr}" ]; then
        echo "cache_ost: error: failed to resolve oss_ip for ${ost_name}" >&2
        return 1
    fi
    dataset=$(get_ost_dataset ${oss_ipaddr} ${fsname} ${ost_name})
    if [ -z "${dataset}" ]; then
        echo "cache_ost: error: failed to resolve dataset for ${ost_name} from oss_ip: ${oss_ipaddr}" >&2
        return 1
    fi
    resolve_guids ${oss_ipaddr} ${dataset}
    if [ -z "${guid}" ]; then
        echo "cache_ost: error: failed to resolve guid for ${ost_name} from dataset: ${dataset}" >&2
        return 1
    fi

    cache_file=$(get_cache_file ${fsname} ${mdt} ${ost_name})
    if read_ost_cache "${cache_file}" "${guid}"; then
        echo "${ost_name}: up to date"
        return 0
    fi

    resolve_ost_objs ${oss_ipaddr} ${dataset} > /dev/null || return 1
    if ! write_ost_cache "${cache_file}" "${guid}"; then
        echo "cache_ost: error: cache not written: ${cache_file}" >&2
        return 1
    fi
    echo "${ost_name}: cached"

    return 0
}

# ============================================================
# Fill the cache for all active OSTs in a Lustre filesystem
# ============================================================
fill_ost_cache() {
    local fsname=$1
    local mdt=$2
    local ost_list="" line="" ost_name=""
    local res=0

    # One line for each OST: osp.<fsname>-<ost_name>-osc-<mdt>.active=<0|1>
    ost_list=$(lctl get_param "osp.${fsname}-OST*-osc-${mdt}.active")
    if [ -z "${ost_list}" ]; then
        echo "fill_ost_cache: error: no OSTs found for ${fsname}-${mdt}" >&2
        return 1
    fi

    # NOTE: Don't use 'while read' here, as ssh would swallow the rest of the list
    for line in ${ost_list}; do
        ost_name=${line#"osp.${fsname}-"}
        ost_name=${ost_name%%-osc-*}
        if [ "${line##*=}" = "0" ]; then
            echo "${ost_name}: inactive"
        elif ! cache_ost ${fsname} ${mdt} ${ost_name}; then
            echo "${ost_name}: failed"
            res=1
        fi
    done

    return $res
}

# ============================================================
# Main
# ============================================================
main() {
    local ret=0
    parse_input "${@}"
    if [ "$__fill_cache__" -eq 1 ]; then
        fill_ost_cache ${__fsname__} ${__mdt__}
        return $?
    fi
    echo "$__scriptname__: fsname=${__fsname__} mdt=${__mdt__} ost_idx=${__ost_idx__} oid=${__oid__}" >&2

    # Derive OST hex index and name from OST index
    ost_idx_hex=$(printf '%04x' "${__ost_idx__}")
    echo "ost_idx_hex: ${ost_idx_hex}"
    ost_name="OST${ost_idx_hex}"
    echo "ost_name: ${ost_name}"

    # Check that OST is active on this MDS
    is_active_ost ${__fsname__} ${__mdt__} ${ost_name}
    ret=$?
    if [ "$ret" -ne 0 ]; then
        echo -n "No active OST with index ${ost_idx_hex}" >&2
        echo " found for ${__fsname__}-${__mdt__}" >&2
        return $ret
    fi

    # Resolve OSS IP from osp on MDS
    oss_ip=$(get_oss_ip ${__fsname__} ${__mdt__} ${ost_name})
    ret=$?
    if [ "$ret" -ne 0 ] || [ -z "${oss_ip}" ]; then
        echo "Failed to resolve oss_ip for OST with index ${ost_idx_hex}" >&2
        echo " found for ${__fsname__}-${__mdt__}" >&2
        [ "$ret" -eq 0 ] && ret=1
        return $ret
    fi
    echo "oss_ip: ${oss_ip}"

    # Resolve ZFS dataset on OSS via osp on MDS
    dataset=$(get_ost_dataset ${oss_ip} ${__fsname__} ${ost_name})
    ret=$?
    if [ "$ret" -ne 0 ] || [ -z "${dataset}" ]; then
        echo -n "Failed to resolve dataset from oss_ip: ${oss_ip}" >&2
        echo " for OST with index ${ost_idx_hex} for ${__fsname__}-${__mdt__}" >&2
        [ "$ret" -eq 0 ] && ret=1
        return $ret
    fi

    # Set zdb command
    zdb_init ${oss_ip}
    ret=$?
    [ "$ret" -ne 0 ] && return $ret
    echo "using: $__zdb__"

    # If snapshot name is given apply to dataset
    if [ -n "$__snapname__" ]; then
        dataset="${dataset}@${__snapname__}"
    fi
    echo "dataset: ${dataset}"

    # Resolve ZFS object id from FID
    cache_file=$(get_cache_file ${__fsname__} ${__mdt__} ${ost_name})
    t1=$(date +%s%N)
    fid_to_zfs_obj ${oss_ip} ${dataset} ${__oid__} "${cache_file}"
    ret=$?
    t2=$(date +%s%N)
    echo "fid_to_zfs_obj: $(((t2-t1)/1000000)) ms" >&2

    return $ret
}

# === Main ===
main "${@}"
exit $?