# ############################################################################
# Platform Variables

#DC=dmd -m64 -g -d
#INCS=-I$(INST_INC)
#DEFS=-version=Dpq2_Static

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

ifeq ($(DAS2_LIB),)
DAS2_LIB=$(INST_NAT_LIB)/libdas3.a
endif

# File Patterns ############################################################ #

BUILD_BINS=$(patsubst %, $(BD)/%, $(BINS))
INST_BINS=$(patsubst %, $(INST_NAT_BIN)/%, $(BINS))
PY_SCRIPTS=dastlm_src_update
INST_SCRIPTS=$(patsubst %, $(INST_NAT_BIN)/%, $(PY_SCRIPTS))

# Pattern Rules ############################################################ #

$(INST_NAT_BIN)/%:$(BD)/%
	install -D -m 775 $< $@

$(INST_NAT_BIN)/%:apps/%
	install -D -m 775 $< $@

#env DAS2_LIB=$(DAS2_LIB) dub build --single --skip-registry=standard $<
$(BD)/%:apps/%.d $(LIB_SRC_FILES)
	env DAS2_LIB=$(DAS2_LIB) dub build --single $<
	-mv $(subst .d,,$< ) $@

# Build using -c das2 (version(das2) in code)

#env DAS2_LIB=$(DAS2_LIB) dub build --single --skip-registry=standard -c das2 $<
$(BD)/%2:apps/%.d $(LIB_SRC_FILES)
	env DAS2_LIB=$(DAS2_LIB) dub build --single -c das2 $<
	mv $(subst .d,2,$<) $@

# Single-file test programs live in test/ (e.g. the real-time feeder).  apps/
# has no match for these, so make falls through to this rule for $(BD)/<name>.
$(BD)/%:test/%.d $(LIB_SRC_FILES)
	env DAS2_LIB=$(DAS2_LIB) dub build --single $<
	-mv $(subst .d,,$< ) $@

# $(DC) -i $(DEFS) $(INCS) -od=$(BD) -of=$@ $^

# ########################################################################## #
# Explicit Rules

.PHONY: test vars install test clean build set_local test_setup test_remove test_rt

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
test:
	env DAS2_LIB=$(DAS2_LIB) dub test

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


