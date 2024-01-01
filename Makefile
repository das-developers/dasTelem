
ifeq ($(PREFIX),)
ifeq ($(HOME),)
PREFIX=$(USERPROFILE)/tracers
else
PREFIX=$(HOME)/tracers
endif
endif

ifeq ($(INST_ETC),)
INST_ETC=$(PREFIX)/etc
endif

ifeq ($(INST_INC),)
INST_INC=$(PREFIX)/include/d
endif

ifeq ($(N_ARCH),)
N_ARCH:=$(shell uname)_$(shell uname -m)
endif

ifeq ($(INST_NAT_BIN),)
INST_NAT_BIN=$(PREFIX)/bin/$(N_ARCH)
endif

ifeq ($(INST_NAT_LIB),)
INST_NAT_LIB=$(PREFIX)/lib/$(N_ARCH)
endif

ifeq ($(DB_ADMIN),)
DB_ADMIN=postgres
endif

# Set a default database name if none is provided in the environment
ifeq ($(DASTELEM),)
DASTELEM=postgresql://tlm_reader@localhost/dastelem
endif

ifeq ($(DB_NAME),)
DB_NAME=$(shell basename $(DASTELEM))
endif

BD:=build.$(N_ARCH)


##############################################################################
# Native Platform specific include

UNAME = $(shell uname)

include $(UNAME).mak
