#!/bin/bash
# -*- coding: utf-8 -*-
#
# --- BEGIN_HEADER ---
#
# lustre_zdb - lustre zdb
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

declare __zdb__="zdb"
declare -r __lustre_zdb_lib__="/usr/local/lib/lustre_zdb.so"

# ============================================================
# Check if __lustre_zdb_lib__ exists and preload it to zdb
# ============================================================
zdb_init() {
    local oss_ipaddr=$1
    global __zdb__="zdb"
    if [ ! -f "${__lustre_zdb_lib__}" ]; then
        # No local zdb lib extension found
        # (using default zdb) 
        return 0
    else
        # Make sure __lustre_zdb_lib__ is present and updated on the OSS
        rsync -aL "${__lustre_zdb_lib__}" "${oss_ipaddr}:/usr/local/lib/"
        ret=$?
        if [ "$ret" -eq 0 ]; then
            __zdb__="LD_PRELOAD=${__lustre_zdb_lib__} zdb"
        fi
    fi

    return 0
}
