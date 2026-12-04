# ############################################################################
# Platform Variables

#DC=dmd -m64 -g -d
#INCS=-I$(INST_INC)
#DEFS=-version=Dpq2_Static

# Plain make builds the apps.  Said outright because make otherwise takes the
# first explicit target in the file, wherever a new rule happens to land.
.DEFAULT_GOAL:=build

# What I'm building ######################################################## #

BINS=dastlm_l2db_reader dastlm_l2db_reader2 dastlm_l0db_meta dastlm_l0db_reader \
 dastlm_l1db_reader dastlm_l1db_reader2 dastlm_l1db_report dastlm_l0db_cover \
 dastlm_l0db_cover2 dastlm_l1db_monitor dastlm_db_curate tt2k_utc dastlm_admin

# What it depends on ####################################################### #
LIB_SRC=calib.d codec.d config.d dbase.d decode.d decomp.d dtypes.d encode.d \
 item.d packet.d dbstream.d dbtime.d
LIB_SRC_FILES=$(patsubst %, src/dastelem/%, $(LIB_SRC))

# What I'm loading ######################################################### #

SQL=common hardware level0 level1 quicklook level2
SQL_FILES=$(patsubst %, sql/%.sql, $(SQL))
SQL_ARGS_LIST=$(patsubst %, -f%, $(SQL_FILES))

ifneq ($(DB_HOST),)
SET_DB_HOST:=-h $(DB_HOST)
endif

ifneq ($(DB_PORT),)
SET_DB_PORT:=-p $(DB_PORT)
endif

PSQL=psql -U $(DB_ADMIN) -d $(DB_NAME) $(SET_DB_HOST) $(SET_DB_PORT) -v ON_ERROR_STOP=on 
#PSQL=psql -U $(DB_ADMIN) -d $(DB_NAME) -v ON_ERROR_STOP=on 

# Get das2C ################################################################ #

# das3d's dub recipe reads both from the environment.  By default libdas3 is
# built from the deps/das2C submodule; only the static library is needed, so
# CSPICE and CDF (which das2C would otherwise download) are switched off.
# Set DAS_LIB and DAS_INC to use an installed das2C instead.
DAS2C_DIR:=$(CURDIR)/deps/das2C
ifeq ($(DAS_LIB),)
DAS_LIB=$(DAS2C_DIR)/build.$(N_ARCH)/libdas3.a
BUILD_DAS2C=1
endif
ifeq ($(DAS_INC),)
DAS_INC=$(DAS2C_DIR)
endif
export DAS_LIB DAS_INC

# All D dependencies are git submodules under deps/, pinned by path in
# dub.json and the single-file app headers.  Skipping the registry makes a
# missing one an error instead of a silent download (or a stale hit from
# ~/.dub), and lets the build run on hosts without network access.
DUB_FLAGS=--skip-registry=all

# File Patterns ############################################################ #

BUILD_BINS=$(patsubst %, $(BD)/%, $(BINS))
INST_BINS=$(patsubst %, $(INST_NAT_BIN)/%, $(BINS))
INST_SCRIPTS=

# Pattern Rules ############################################################ #

ifeq ($(BUILD_DAS2C),1)
# Always ask das2C's own make; it rewrites libdas3.a only when an object
# changed, so the apps relink only after a real das2C change.
$(DAS_LIB): FORCE
	$(MAKE) -C $(DAS2C_DIR) SPICE=no CDF=no N_ARCH=$(N_ARCH) build.$(N_ARCH)/libdas3.a

DAS_DEP=$(DAS_LIB)
endif

$(INST_NAT_BIN)/%:$(BD)/%
	install -D -m 775 $< $@

$(INST_NAT_BIN)/%:apps/%
	install -D -m 775 $< $@

$(BD)/%:apps/%.d $(LIB_SRC_FILES) $(DAS_DEP)
	dub build $(DUB_FLAGS) --single $<
	-mv $(subst .d,,$< ) $@

# Build using -c das2 (version(das2) in code)

$(BD)/%2:apps/%.d $(LIB_SRC_FILES) $(DAS_DEP)
	dub build $(DUB_FLAGS) --single -c das2 $<
	mv $(subst .d,2,$<) $@

# Single-file test programs live in test/ (e.g. the real-time feeder).  apps/
# has no match for these, so make falls through to this rule for $(BD)/<name>.
$(BD)/%:test/%.d $(LIB_SRC_FILES) $(DAS_DEP)
	dub build $(DUB_FLAGS) --single $<
	-mv $(subst .d,,$< ) $@

# $(DC) -i $(DEFS) $(INCS) -od=$(BD) -of=$@ $^

# ########################################################################## #
# Explicit Rules

.PHONY: test vars install test clean build set_local test_setup test_remove test_rt test_help FORCE

FORCE:

build: $(BD) $(BUILD_BINS)

vars:
	echo "$(PROGS)"
	echo "$(INST_BINS)"

install: $(INST_BINS) $(INST_SCRIPTS)

$(BD):
	@if [ ! -e "$(BD)" ]; then mkdir $(BD); fi

# Install a small amount of LVPS data to make sure it works
init_db: $(SQL_FILES)
	$(PSQL) -1 $(SQL_ARGS_LIST)

# Test basic operations, but don't change anything in the database
test: $(DAS_DEP)
	dub test $(DUB_FLAGS)

# Spot check that each program starts: --help must exit 0 and print
# something.  Catches link and load failures (a missing shared library, a
# bad libphobos2.so) that building alone does not, and needs no database.
test_help: $(BUILD_BINS)
	@fail=0; for b in $(BUILD_BINS); do \
		out=$$($$b --help 2>&1 </dev/null); rc=$$?; \
		if [ $$rc -ne 0 ] || [ -z "$$out" ]; then \
			echo "FAIL $$b (exit $$rc)"; fail=1; \
		else echo "ok   $$b"; fi; \
	done; exit $$fail

# Privileged (DB superuser): one-time create of the 'unittest' schema, its
# tables, tset_* metadata, NOTIFY triggers, and the tlm_reader data-plane
# grants.  Run by someone who knows the admin password; the schema then stays
# up across many test runs until test_remove.
test_setup:
	$(PSQL) -1 -f test/test_setup.sql

# Privileged (DB superuser): drop the 'unittest' schema and its public metadata.
test_remove:
	$(PSQL) -1 -f test/test_remove.sql

# Data-plane reader test.  Runs as whatever DASTELEM points at -- tlm_reader,
# which test_setup grants write inside unittest.  Requires test_setup first.
test_rt: $(BD)/dastlm_l2db_reader $(BD)/TestRealtime
	BD='$(BD)' READER='$(BD)/dastlm_l2db_reader' FEEDER='$(BD)/TestRealtime' \
		bash test/l2db_reader_realtime.sh

# Old test targets, inspiration for generating a new set
#@echo "Dry-Run Test"
#$(BD)/tis_l0file_import -n -t -y -M cdpu_fm1 test/20230504_160811.ccsds143
#scripts/tis_l1src_update -c $(BD) $(DASFLEX_GET) $(DASFLEX_WS)
#@echo "Real LVPS Test"
#$(BD)/tis_l0file_import -n -y -M cdpu_fm1 test/20230504_160811.ccsds143
#scripts/dastlm_src_update -c $(DASFLEX_PREFIX)/catalog $(DASFLEX_GET) $(DASFLEX_WS)


test/ccsds_hello.so:test/ccsds_hello.c
	gcc -g -Wall -fpic -shared -o $@ $<



clean:
	rm -f -r $(BD)
	
distclean:
	rm -f -r $(BD)


