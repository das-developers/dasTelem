-- Schema for testing the l2db reader
--
-- `make test-prep` loads this to the given DB
-- `make test-clean` removes it from the given DB (separate file)

-- Our level 2 test schema
create schema if not exists l2ut;
grant all on schema l2ut to tlm_read;


drop table if exists l2ut.real_time_t;
drop table if exists l2ut.sw_info_t

delete from tset_ds_var_prop_t where collection = 'L2UT';
delete from tset_ds_var_t      where collection = 'L2UT';
delete from tset_ds_dim_prop_t where collection = 'L2UT';
delete from tset_ds_dim_t      where collection = 'L2UT';
delete from tset_ds_prop_t     where collection = 'L2UT';
delete from tset_ds_inst_t     where collection = 'L2UT';
delete from tset_ds_t          where collection = 'L2UT';


insert into tset_ds_t(collection, dataset, _comment) values
	('L2UT', 'RealTime', 'A small table with a notify trigger used by TestRealTime.d');
;

-- TODO: add metadata

create table if not exists ut.real_time_t(
	tt2k bigint not null primary key,
	y_data real
);

-- TODO: add metadata 

create table if not exists ut.sw_info_t(
	asm_id int not null,

	tt2k bigint not null primary key,
	convect bigint,

	loc_gse real[3] not null,
	bdc_gsm real[3],
	proton_sp real,
	proton_v_gse real[3],
	proton_dens real,
	proton_temp real

);

insert into ut.sw_info_t
(asm_id, tt2k, convect, loc_gse, bdc_gsm, proton_sp, proton_v_gse, proton_dens, proton_temp)
values
(1, to_tt2k('2025-01-01 00:00:00'),0,'{100,200,300}','{1,2,3}',          401,'{11,12,13}',5.1,1000), -- control group
(1, to_tt2k('2025-01-01 00:01:00'),0,'{100,200,300}','{10,NULL,30}',     402,'{11,12,13}',5.2,1001), -- mid-null
(1, to_tt2k('2025-01-01 00:02:00'),0,'{100,200,300}','{NULL,NULL,NULL}', 403,'{11,12,13}',5.3,1002), -- all-null
(1, to_tt2k('2025-01-01 00:03:00'),0,'{100,200,300}','{40,50}',          404,'{11,12,13}',5.4,1003), -- short
(1, to_tt2k('2025-01-01 00:04:00'),0,'{100,200,300}','{60,70,80,90}',    405,'{11,12,13}',5.5,1004), -- long
(1, to_tt2k('2025-01-01 00:05:00'),0,'{100,200,300}','{}',               406,'{11,12,13}',5.6,1005), -- empty
(1, to_tt2k('2025-01-01 00:06:00'),0,'{100,200,300}', NULL,              407,'{11,12,13}',5.7,1006)  -- whole-null
;
