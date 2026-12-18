/* --- BEGIN_HEADER ---

lustre_zdb - shared library extension for lustre backup ZFS zdb
Copyright (C) 2020-2026  The lustrebackup Project by the Science HPC Center at UCPH

This file is part of lustrebackup.

Python lustre backup is free software: you can redistribute it and/or modify
it under the terms of the GNU General Public License as published by
the Free Software Foundation; either version 2 of the License, or
(at your option) any later version.

Python lustre backup is distributed in the hope that it will be useful,
but WITHOUT ANY WARRANTY; without even the implied warranty of
MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
GNU General Public License for more details.

You should have received a copy of the GNU General Public License
along with this program; if not, write to the Free Software
Foundation, Inc., 51 Franklin Street, Fifth Floor, Boston, MA  02110-1301, USA.

-- END_HEADER ---

lustre_zdb.c - LD_PRELOAD shim that stops zdb from scanning whole
directories when you only asked for one object.

zdb calls these two functions in libzpool; this library replaces them
for one zdb run. Nothing else changes, and zdb stays read-only.
 
  zfs_obj_to_path()  zdb -ddddd prints a "path" line for every file or
                     directory. Finding the name scans the parent
                     directory entry by entry, which takes minutes for a
                     large Lustre OST bucket directory (O/0/dN).
                     Replaced: the line reads "path (skipped by lustre_zdb)".
 
  zap_get_stats()    zdb -dddd prints "Fat ZAP stats" before listing a
                     directory; computing them reads every leaf block one
                     at a time. Replaced: returns an error, so zdb leaves
                     the stats out and goes straight to the entries.
 
Finally dmu_prefetch_max is raised from 128 MiB to 1 GiB, so a directory
listing fetches the whole directory in parallel instead of only its first
128 MiB. Same effect as "zdb -o dmu_prefetch_max=1073741824", which on
zdb up to 2.3 fails with "Failed to open libzpool.so to set global
variable" unless the ZFS development package is installed.

No libc calls, so the .so runs on any x86_64 Linux it is compiled for.

Build: gcc -shared -fPIC -O2 -Wall -o lustre_zdb.so lustre_zdb.c
Use:   LD_PRELOAD=/path/to/lustre_zdb.so zdb -ddddd <snapshot> <object> ...
*/

#include <errno.h>
#include <stdint.h>

#define	ZDB_FAST_PREFETCH_MAX	(1U << 30)	/* 1 GiB */

/* Defined in libzpool; weak so the shim still loads if a version lacks it. */
extern unsigned int dmu_prefetch_max __attribute__((weak));

static void __attribute__((constructor))
lustre_zdb_init(void)
{
	if (&dmu_prefetch_max != 0 && dmu_prefetch_max < ZDB_FAST_PREFETCH_MAX)
		dmu_prefetch_max = ZDB_FAST_PREFETCH_MAX;
}

int
zfs_obj_to_path(void *os, uint64_t obj, char *buf, int len)
{
	static const char msg[] = "(skipped by lustre_zdb)";
	int i;

	(void) os;
	(void) obj;
	if (buf == 0 || len <= 0)
		return (EINVAL);
	for (i = 0; i < len - 1 && msg[i] != '\0'; i++)
		buf[i] = msg[i];
	buf[i] = '\0';
	return (0);
}

int
zap_get_stats(void *os, uint64_t zapobj, void *zs)
{
	(void) os;
	(void) zapobj;
	(void) zs;
	return (ENOTSUP);
}