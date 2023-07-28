# ############################################################################
# Platform Variables

#DC=dmd -m64 -g -d
#INCS=-I$(INST_INC)
#DEFS=-version=Dpq2_Static

# ########################################################################## #
# What I'm building

BINS=dastlm_l0db_meta dastlm_l0db_reader dastlm_l1db_reader dastlm_l1db_reader2 tt2k_utc

# ########################################################################## #
# File Patterns

BUILD_BINS=$(patsubst %, $(BD)/%, $(BINS))
INST_BINS=$(patsubst %, $(INST_NAT_BIN)/%, $(BINS))

# ########################################################################## #
# Pattern Rules

$(INST_NAT_BIN)/%:$(BD)/%
	install -D -m 775 $< $@

$(INST_NAT_BIN)/%.sh:scripts/%.sh
	install -D -m 775 $< $@	

$(BD)/%:scripts/%.d
	env DAS2_LIB=$(INST_NAT_LIB)/libdas2.3.a dub build --single $<
	mv $(subst .d,,$< )$@

# Build using -c das2 (version(das2) in code)
$(BD)/%2:scripts/%.d
	env DAS2_LIB=$(INST_NAT_LIB)/libdas2.3.a dub build --single -c das2 $<
	mv $(subst .d,2,$<) $@

# $(DC) -i $(DEFS) $(INCS) -od=$(BD) -of=$@ $^

# ########################################################################## #
# Explicit Rules

.PHONY: test

build: $(BD) $(BUILD_BINS)

vars:
	echo "$(PROGS)"
	echo "$(INST_BINS)"

install: $(INST_BINS)

$(BD):
	@if [ ! -e "$(BD)" ]; then mkdir $(BD); fi

# Test basic operations, but don't change anything in the database
test: $(BUILD_BINS)
	@echo "Dry-Run Test"
	$(BD)/tis_l0file_import -n -t -y -M cdpu_fm1 test/20230504_160811.ccsds143
	scripts/tis_l1src_update -c $(BD) $(DASFLEX_GET) $(DASFLEX_WS)
	
# Install a small amount of LVPS data to make sure it works
init: $(BUILD_DINS)
	@echo "Real LVPS Test"
	$(BD)/tis_l0file_import -n -y -M cdpu_fm1 test/20230504_160811.ccsds143
	scripts/dastlm_src_update -c $(DASFLEX_PREFIX)/catalog $(DASFLEX_GET) $(DASFLEX_WS)

clean:
	rm -f -r $(BD)
	
distclean:
	rm -f -r $(BD)


