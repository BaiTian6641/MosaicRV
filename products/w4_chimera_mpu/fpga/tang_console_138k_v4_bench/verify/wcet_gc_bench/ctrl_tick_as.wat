(module
 (type $0 (func (param i32) (result i64)))
 (memory $0 1 1)
 (data $0 (i32.const 16384) "xV4\12")
 (data $0.1 (i32.const 16400) "%#\"\84\e4\9c\f2\cb")
 (data $1 (i32.const 16408) "\01\00\00\00\03\00\00\00\06\00\00\00\08\00\00\00\08\00\00\00\06\00\00\00\03\00\00\00\01")
 (export "ctrl_tick" (func $verify/wcet_gc_bench/ctrl_tick_as/ctrl_tick))
 (export "memory" (memory $0))
 (func $verify/wcet_gc_bench/ctrl_tick_as/ctrl_tick (param $0 i32) (result i64)
  (local $1 i32)
  (local $2 i32)
  (local $3 i32)
  (local $4 i32)
  (local $5 i32)
  (local $6 i32)
  i32.const 16384
  i32.load
  local.set $1
  i32.const 16388
  i32.load
  local.set $2
  loop $for-loop|0
   local.get $3
   i32.const 8
   i32.lt_s
   if
    local.get $2
    i32.const 2
    i32.shl
    i32.const 1024
    i32.add
    local.get $1
    i32.const 1664525
    i32.mul
    i32.const 1013904223
    i32.add
    local.tee $1
    i32.const 20
    i32.shr_u
    i32.store
    local.get $2
    i32.const 1
    i32.add
    i32.const 7
    i32.and
    local.set $2
    local.get $3
    i32.const 1
    i32.add
    local.set $3
    br $for-loop|0
   end
  end
  i32.const 16384
  local.get $1
  i32.store
  i32.const 16388
  local.get $2
  i32.store
  i32.const 0
  local.set $3
  i32.const 0
  local.set $1
  loop $for-loop|1
   local.get $1
   i32.const 8
   i32.lt_s
   if
    local.get $3
    local.get $1
    local.get $2
    i32.add
    i32.const 7
    i32.and
    i32.const 2
    i32.shl
    i32.const 1024
    i32.add
    i32.load
    local.get $1
    i32.const 2
    i32.shl
    i32.const 16408
    i32.add
    i32.load
    i32.mul
    i32.add
    local.set $3
    local.get $1
    i32.const 1
    i32.add
    local.set $1
    br $for-loop|1
   end
  end
  i32.const 16392
  i32.load
  local.get $0
  i32.const 15
  i32.and
  i32.const 4
  i32.shl
  i32.const 1920
  i32.add
  local.get $3
  i32.const 910
  i32.mul
  i32.const 16384
  i32.add
  i32.const 15
  i32.shr_s
  local.tee $5
  i32.sub
  local.tee $2
  i32.const 3
  i32.shl
  i32.add
  local.tee $1
  i32.const 65536
  i32.gt_s
  if (result i32)
   i32.const 65536
   local.set $1
   i32.const 1
  else
   local.get $1
   i32.const -65536
   i32.lt_s
   if (result i32)
    i32.const -65536
    local.set $1
    i32.const 1
   else
    i32.const 0
   end
  end
  local.set $4
  i32.const 16392
  local.get $1
  i32.store
  local.get $2
  i32.const 16396
  i32.load
  i32.sub
  local.set $3
  i32.const 16396
  local.get $2
  i32.store
  local.get $2
  i32.const 242483
  i32.mul
  i32.const 16
  i32.shr_s
  local.get $1
  i32.const 19661
  i32.mul
  i32.const 16
  i32.shr_s
  i32.add
  local.get $3
  i32.const 117965
  i32.mul
  i32.const 16
  i32.shr_s
  i32.add
  local.tee $3
  i32.const 32767
  i32.gt_s
  if (result i32)
   i32.const 32767
   local.set $3
   local.get $4
   i32.const 2
   i32.or
  else
   local.get $3
   i32.const -32768
   i32.lt_s
   if (result i32)
    i32.const -32768
    local.set $3
    local.get $4
    i32.const 2
    i32.or
   else
    local.get $4
   end
  end
  local.set $1
  i32.const 1088
  local.get $0
  i32.store8
  i32.const 1089
  local.get $0
  i32.const 8
  i32.shr_s
  i32.store8
  i32.const 1090
  local.get $5
  i32.store8
  i32.const 1091
  local.get $5
  i32.const 8
  i32.shr_s
  i32.store8
  i32.const 1092
  local.get $3
  i32.store8
  i32.const 1093
  local.get $3
  i32.const 8
  i32.shr_s
  i32.store8
  i32.const 1094
  local.get $1
  i32.const 4
  i32.or
  local.get $1
  local.get $5
  i32.const 2048
  i32.gt_s
  select
  local.tee $6
  i32.store8
  i32.const 1095
  local.get $0
  i32.store8
  i32.const 65535
  local.set $1
  i32.const 0
  local.set $2
  loop $for-loop|2
   local.get $2
   i32.const 8
   i32.lt_s
   if
    local.get $1
    local.get $2
    i32.const 1088
    i32.add
    i32.load8_u
    i32.const 8
    i32.shl
    i32.xor
    local.set $1
    i32.const 0
    local.set $4
    loop $for-loop|3
     local.get $4
     i32.const 8
     i32.lt_s
     if
      local.get $1
      i32.const 32768
      i32.and
      if (result i32)
       local.get $1
       i32.const 1
       i32.shl
       i32.const 4129
       i32.xor
       i32.const 65535
       i32.and
      else
       local.get $1
       i32.const 1
       i32.shl
       i32.const 65535
       i32.and
      end
      local.set $1
      local.get $4
      i32.const 1
      i32.add
      local.set $4
      br $for-loop|3
     end
    end
    local.get $2
    i32.const 1
    i32.add
    local.set $2
    br $for-loop|2
   end
  end
  i32.const 16400
  i32.const 16400
  i32.load
  local.get $1
  i32.const 65535
  i32.and
  local.get $5
  i32.const 65535
  i32.and
  i32.const 16
  i32.shl
  i32.or
  i32.xor
  i32.const 16777619
  i32.mul
  local.tee $1
  i32.const 16
  i32.shl
  local.get $1
  i32.const 16
  i32.shr_u
  i32.or
  i32.const 16404
  i32.load
  local.get $0
  i32.const 255
  i32.and
  local.get $3
  i32.const 65535
  i32.and
  i32.const 16
  i32.shl
  local.get $6
  i32.const 255
  i32.and
  i32.const 8
  i32.shl
  i32.or
  i32.or
  i32.xor
  i32.xor
  i32.const 16777619
  i32.mul
  local.tee $0
  i32.const 13
  i32.shr_u
  local.get $1
  i32.xor
  i32.const 1640531527
  i32.sub
  local.tee $1
  i32.store
  i32.const 16404
  local.get $0
  i32.store
  local.get $1
  i64.extend_i32_u
  local.get $0
  i64.extend_i32_u
  i64.const 32
  i64.shl
  i64.or
 )
)
