# ############################################################################
# Platform Variables

#DC=dmd -m64 -g -d
#INCS=-I$(INST_INC)
#DEFS=-version=Dpq2_Static

# What I'm building ######################################################## #

BINS=dastlm_l2db_reader dastlm_l2db_reader2 dastlm_l0db_meta dastlm_l0db_reader \
 dastlm_l1db_reader dastlm_l1db_reader2 dastlm_l1db_report dastlm_l0db_cover \
 dastlm_l0db_cover2 dastlm_l1db_monitor dastlm_db_curate tt2k_utc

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

$(INST_NAT_BIN)/%:scripts/%
	install -D -m 775 $< $@

#env DAS2_LIB=$(DAS2_LIB) dub build --single --skip-registry=standard $<
$(BD)/%:scripts/%.d $(LIB_SRC_FILES)
	env DAS2_LIB=$(DAS2_LIB) dub build --single $<
	-mv $(subst .d,,$< ) $@

# Build using -c das2 (version(das2) in code)

#env DAS2_LIB=$(DAS2_LIB) dub build --single --skip-registry=standard -c das2 $<
$(BD)/%2:scripts/%.d $(LIB_SRC_FILES)
	env DAS2_LIB=$(DAS2_LIB) dub build --single -c das2 $<
	mv $(subst .d,2,$<) $@

# $(DC) -i $(DEFS) $(INCS) -od=$(BD) -of=$@ $^

# ########################################################################## #
# Explicit Rules

.PHONY: test vars install test clean build set_local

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


