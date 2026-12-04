#!/bin/bash

# Copyright (C) 2023-2026 Chris Piker <chris-piker@uiowa.edu>
# SPDX-License-Identifier: MIT-0

# Run script as user postgres

umask 0027


# Working directory for tmp files
TMPDIR=/tmp

# Where we are going to store the db dumps
BACK_DIR=/var/lib/postgresql/12/backup

# Where the significant configuration files live
ETC_DIR=/etc/postgresql/12/main

# PSQL binary
PSQL=/usr/bin/psql

# PG_DUMP binary
PG_DUMP=/usr/bin/pg_dump

# Use custom compress format, other main option is -Fp for plain text
#FORMAT=-Fp
FORMAT=-Fc

# pgd = PostgreSQL Dump (use with -Fc)
# sql = Structure Query Language (use with -Fp)
#DUMPEXT=sql
DUMPEXT=pgd

# PG_DUMPALL command
PG_DUMPALL=/usr/bin/pg_dumpall

QUERY="\"select datname from pg_database where datname not like 'template%' order by datname;\""

sh -c "$PSQL -U postgres -d template1 -A -t -c $QUERY > $TMPDIR/db_list.txt"

# Get the individual databases
for db in `cat $TMPDIR/db_list.txt`; do
	echo "Backing up database $db..."
	$PG_DUMP -U postgres $FORMAT -f $BACK_DIR/$db.$DUMPEXT.tmp $db
	
	if [ -e "$BACK_DIR/$db.$DUMPEXT" ] ; then
		for item in $(md5sum $BACK_DIR/$db.$DUMPEXT); do
			sOldSum=$item
			break
		done
		
		for item in $(md5sum $BACK_DIR/$db.$DUMPEXT.tmp); do
			sNewSum=$item
			break
		done
		
		if [ ${sOldSum} = ${sNewSum} ]; then
			echo "   ${db} unchanged, retaining old backup"
			rm $BACK_DIR/$db.$DUMPEXT.tmp
		else
			echo "   ${db} changed, new backup: ${db}.$DUMPEXT"
			mv $BACK_DIR/$db.$DUMPEXT.tmp $BACK_DIR/$db.$DUMPEXT
		fi
	else
		echo "   ${db} backed up to: ${BACK_DIR}/${db}.$DUMPEXT"
		mv $BACK_DIR/$db.$DUMPEXT.tmp $BACK_DIR/$db.$DUMPEXT
	fi
done
chmod 640 $BACK_DIR/*.$DUMPEXT

# Get the global objects
echo "Backing up user and group info to $BACK_DIR/users.sql"

# These always use plain text format...
$PG_DUMPALL -U postgres -g > $BACK_DIR/users.sql
chmod 600 $BACK_DIR/users.sql

# Backup the configuration files
echo "Backing up configuration to $BACK_DIR"
cp -p $ETC_DIR/pg_hba.conf $BACK_DIR/pg_hba.conf
cp -p $ETC_DIR/pg_ident.conf $BACK_DIR/pg_ident.conf
cp -p $ETC_DIR/postgresql.conf $BACK_DIR/postgresql.conf


# cleanup the tmp file
rm $TMPDIR/db_list.txt


