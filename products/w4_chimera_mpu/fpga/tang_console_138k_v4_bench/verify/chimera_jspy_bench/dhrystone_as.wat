(module
 (type $0 (func (result i64)))
 (type $1 (func))
 (memory $0 1 1)
 (data $0 (i32.const 16384) "DHRYSTONE PROGRAM, SOME STRING")
 (data $1 (i32.const 16415) "DHRYSTONE PROGRAM, 1\'ST STRING")
 (data $2 (i32.const 16446) "DHRYSTONE PROGRAM, 2\'ND STRING")
 (data $3 (i32.const 16477) "DHRYSTONE PROGRAM, 3\'RD STRING")
 (export "run_dhrystone" (func $products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/chimera_jspy_bench/dhrystone_as/run_dhrystone))
 (export "memory" (memory $0))
 (func $products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/chimera_jspy_bench/dhrystone_as/run_dhrystone (result i64)
  (local $0 i32)
  (local $1 i32)
  loop $for-loop|0
   local.get $0
   i32.const 50
   i32.lt_s
   if
    local.get $0
    i32.const 2
    i32.shl
    i32.const 2048
    i32.add
    i32.const 0
    i32.store
    local.get $0
    i32.const 1
    i32.add
    local.set $0
    br $for-loop|0
   end
  end
  i32.const 0
  local.set $0
  loop $for-loop|1
   local.get $0
   i32.const 2500
   i32.lt_s
   if
    local.get $0
    i32.const 2
    i32.shl
    i32.const 4096
    i32.add
    i32.const 0
    i32.store
    local.get $0
    i32.const 1
    i32.add
    local.set $0
    br $for-loop|1
   end
  end
  i32.const 1544
  i32.const 0
  i32.store
  i32.const 1548
  i32.const 0
  i32.store
  i32.const 1552
  i32.const 0
  i32.store
  i32.const 1556
  i32.const 0
  i32.store
  i32.const 0
  local.set $0
  loop $for-loop|2
   local.get $0
   i32.const 64
   i32.lt_u
   if
    local.get $0
    i32.const 1024
    i32.add
    i32.const 0
    i32.store
    local.get $0
    i32.const 1088
    i32.add
    i32.const 0
    i32.store
    local.get $0
    i32.const 4
    i32.add
    local.set $0
    br $for-loop|2
   end
  end
  i32.const 1540
  i32.const 1024
  i32.store
  i32.const 1536
  i32.const 1088
  i32.store
  i32.const 1088
  i32.const 1024
  i32.store
  i32.const 1092
  i32.const 0
  i32.store
  i32.const 1096
  i32.const 2
  i32.store
  i32.const 1100
  i32.const 40
  i32.store
  i32.const 0
  local.set $0
  loop $while-continue|0
   local.get $0
   i32.const 1104
   i32.add
   local.get $0
   i32.const 16384
   i32.add
   i32.load8_u
   local.tee $1
   i32.store8
   local.get $1
   if
    local.get $0
    i32.const 1
    i32.add
    local.set $0
    br $while-continue|0
   end
  end
  i32.const 0
  local.set $0
  loop $while-continue|01
   local.get $0
   i32.const 1280
   i32.add
   local.get $0
   i32.const 16415
   i32.add
   i32.load8_u
   local.tee $1
   i32.store8
   local.get $1
   if
    local.get $0
    i32.const 1
    i32.add
    local.set $0
    br $while-continue|01
   end
  end
  i32.const 5724
  i32.const 10
  i32.store
  i32.const 1560
  i32.const 1000
  i32.store
  i32.const 1564
  i32.const 2000
  i32.store
  i32.const 1568
  i32.const 1000
  i32.store
  call $products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/chimera_jspy_bench/dhrystone_as/dhrystone_loop
  call $products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/chimera_jspy_bench/dhrystone_as/dhrystone_verify
 )
 (func $products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/chimera_jspy_bench/dhrystone_as/dhrystone_verify (result i64)
  (local $0 i32)
  (local $1 i64)
  (local $2 i32)
  (local $3 i32)
  (local $4 i32)
  (local $5 i32)
  (local $6 i32)
  (local $7 i32)
  (local $8 i32)
  (local $9 i32)
  (local $10 i32)
  (local $11 i64)
  i32.const 1544
  i32.load
  i32.const 5
  i32.ne
  local.tee $3
  i32.const 1
  i32.add
  local.get $3
  i32.const 1548
  i32.load
  i32.const 1
  i32.ne
  select
  local.tee $3
  i32.const 1
  i32.add
  local.get $3
  i32.const 1552
  i32.load
  i32.const 65
  i32.ne
  select
  local.tee $3
  i32.const 1
  i32.add
  local.get $3
  i32.const 1556
  i32.load
  i32.const 66
  i32.ne
  select
  local.tee $3
  i32.const 1
  i32.add
  local.get $3
  i32.const 2080
  i32.load
  i32.const 7
  i32.ne
  select
  local.tee $3
  i32.const 1
  i32.add
  local.get $3
  i32.const 2084
  i32.load
  i32.const 7
  i32.ne
  select
  local.tee $3
  i32.const 1
  i32.add
  local.get $3
  i32.const 2200
  i32.load
  i32.const 8
  i32.ne
  select
  local.tee $3
  i32.const 1
  i32.add
  local.get $3
  i32.const 5724
  i32.load
  i32.const 210
  i32.ne
  select
  local.tee $3
  i32.const 1
  i32.add
  local.get $3
  i32.const 5728
  i32.load
  i32.const 8
  i32.ne
  select
  local.tee $3
  i32.const 1
  i32.add
  local.get $3
  i32.const 5732
  i32.load
  i32.const 8
  i32.ne
  select
  local.tee $3
  i32.const 1
  i32.add
  local.get $3
  i32.const 9728
  i32.load
  i32.const 7
  i32.ne
  select
  local.tee $3
  i32.const 1
  i32.add
  local.get $3
  i32.const 1540
  i32.load
  local.tee $4
  i32.const 1536
  i32.load
  local.tee $3
  i32.load
  i32.ne
  select
  local.tee $5
  i32.const 1
  i32.add
  local.get $5
  local.get $4
  i32.load
  local.get $4
  i32.ne
  select
  local.tee $5
  i32.const 1
  i32.add
  local.get $5
  local.get $3
  i32.const 4
  i32.add
  i32.load
  select
  local.tee $5
  i32.const 1
  i32.add
  local.get $5
  local.get $3
  i32.const 8
  i32.add
  i32.load
  i32.const 2
  i32.ne
  select
  local.tee $5
  i32.const 1
  i32.add
  local.get $5
  local.get $3
  i32.const 12
  i32.add
  i32.load
  i32.const 17
  i32.ne
  select
  local.tee $5
  i32.const 1
  i32.add
  local.get $3
  i32.const 16
  i32.add
  local.set $7
  loop $while-continue|0
   local.get $0
   local.get $7
   i32.add
   i32.load8_u
   local.tee $8
   local.get $0
   i32.const 16384
   i32.add
   i32.load8_u
   local.tee $9
   i32.sub
   local.set $10
   local.get $8
   i32.eqz
   local.get $8
   local.get $9
   i32.ne
   i32.or
   i32.eqz
   if
    local.get $0
    i32.const 1
    i32.add
    local.set $0
    br $while-continue|0
   end
  end
  local.get $5
  local.get $10
  select
  local.tee $0
  i32.const 1
  i32.add
  local.get $0
  local.get $4
  i32.const 4
  i32.add
  i32.load
  select
  local.tee $0
  i32.const 1
  i32.add
  local.get $0
  local.get $4
  i32.const 8
  i32.add
  i32.load
  i32.const 1
  i32.ne
  select
  local.tee $0
  i32.const 1
  i32.add
  local.get $0
  local.get $4
  i32.const 12
  i32.add
  i32.load
  i32.const 18
  i32.ne
  select
  local.tee $5
  i32.const 1
  i32.add
  local.get $4
  i32.const 16
  i32.add
  local.set $7
  i32.const 0
  local.set $0
  loop $while-continue|01
   local.get $0
   local.get $7
   i32.add
   i32.load8_u
   local.tee $8
   local.get $0
   i32.const 16384
   i32.add
   i32.load8_u
   local.tee $9
   i32.sub
   local.set $10
   local.get $8
   i32.eqz
   local.get $8
   local.get $9
   i32.ne
   i32.or
   i32.eqz
   if
    local.get $0
    i32.const 1
    i32.add
    local.set $0
    br $while-continue|01
   end
  end
  local.get $5
  local.get $10
  select
  local.tee $0
  local.get $0
  i32.const 1
  i32.add
  i32.const 1568
  i32.load
  local.tee $0
  i32.const 1564
  i32.load
  i32.const 1560
  i32.load
  i32.sub
  i32.eq
  local.get $0
  i32.const 0
  i32.gt_s
  i32.and
  select
  if
   i64.const 0
   return
  end
  i64.const -3750763034362895579
  local.set $1
  i32.const 1544
  i64.load32_s
  local.set $11
  i32.const 0
  local.set $0
  loop $for-loop|0
   local.get $0
   i32.const 8
   i32.lt_s
   if
    local.get $1
    local.get $11
    local.get $0
    i64.extend_i32_s
    i64.const 3
    i64.shl
    i64.shr_u
    i64.const 255
    i64.and
    i64.xor
    i64.const 1099511628211
    i64.mul
    local.set $1
    local.get $0
    i32.const 1
    i32.add
    local.set $0
    br $for-loop|0
   end
  end
  i32.const 1548
  i64.load32_s
  local.set $11
  i32.const 0
  local.set $0
  loop $for-loop|02
   local.get $0
   i32.const 8
   i32.lt_s
   if
    local.get $1
    local.get $11
    local.get $0
    i64.extend_i32_s
    i64.const 3
    i64.shl
    i64.shr_u
    i64.const 255
    i64.and
    i64.xor
    i64.const 1099511628211
    i64.mul
    local.set $1
    local.get $0
    i32.const 1
    i32.add
    local.set $0
    br $for-loop|02
   end
  end
  i32.const 1552
  i64.load32_s
  local.set $11
  i32.const 0
  local.set $0
  loop $for-loop|03
   local.get $0
   i32.const 8
   i32.lt_s
   if
    local.get $1
    local.get $11
    local.get $0
    i64.extend_i32_s
    i64.const 3
    i64.shl
    i64.shr_u
    i64.const 255
    i64.and
    i64.xor
    i64.const 1099511628211
    i64.mul
    local.set $1
    local.get $0
    i32.const 1
    i32.add
    local.set $0
    br $for-loop|03
   end
  end
  i32.const 1556
  i64.load32_s
  local.set $11
  i32.const 0
  local.set $0
  loop $for-loop|04
   local.get $0
   i32.const 8
   i32.lt_s
   if
    local.get $1
    local.get $11
    local.get $0
    i64.extend_i32_s
    i64.const 3
    i64.shl
    i64.shr_u
    i64.const 255
    i64.and
    i64.xor
    i64.const 1099511628211
    i64.mul
    local.set $1
    local.get $0
    i32.const 1
    i32.add
    local.set $0
    br $for-loop|04
   end
  end
  i32.const 2080
  i64.load32_s
  local.set $11
  i32.const 0
  local.set $0
  loop $for-loop|05
   local.get $0
   i32.const 8
   i32.lt_s
   if
    local.get $1
    local.get $11
    local.get $0
    i64.extend_i32_s
    i64.const 3
    i64.shl
    i64.shr_u
    i64.const 255
    i64.and
    i64.xor
    i64.const 1099511628211
    i64.mul
    local.set $1
    local.get $0
    i32.const 1
    i32.add
    local.set $0
    br $for-loop|05
   end
  end
  i32.const 2084
  i64.load32_s
  local.set $11
  i32.const 0
  local.set $0
  loop $for-loop|06
   local.get $0
   i32.const 8
   i32.lt_s
   if
    local.get $1
    local.get $11
    local.get $0
    i64.extend_i32_s
    i64.const 3
    i64.shl
    i64.shr_u
    i64.const 255
    i64.and
    i64.xor
    i64.const 1099511628211
    i64.mul
    local.set $1
    local.get $0
    i32.const 1
    i32.add
    local.set $0
    br $for-loop|06
   end
  end
  i32.const 2200
  i64.load32_s
  local.set $11
  i32.const 0
  local.set $0
  loop $for-loop|07
   local.get $0
   i32.const 8
   i32.lt_s
   if
    local.get $1
    local.get $11
    local.get $0
    i64.extend_i32_s
    i64.const 3
    i64.shl
    i64.shr_u
    i64.const 255
    i64.and
    i64.xor
    i64.const 1099511628211
    i64.mul
    local.set $1
    local.get $0
    i32.const 1
    i32.add
    local.set $0
    br $for-loop|07
   end
  end
  i32.const 5724
  i64.load32_s
  local.set $11
  i32.const 0
  local.set $0
  loop $for-loop|08
   local.get $0
   i32.const 8
   i32.lt_s
   if
    local.get $1
    local.get $11
    local.get $0
    i64.extend_i32_s
    i64.const 3
    i64.shl
    i64.shr_u
    i64.const 255
    i64.and
    i64.xor
    i64.const 1099511628211
    i64.mul
    local.set $1
    local.get $0
    i32.const 1
    i32.add
    local.set $0
    br $for-loop|08
   end
  end
  i32.const 5728
  i64.load32_s
  local.set $11
  i32.const 0
  local.set $0
  loop $for-loop|09
   local.get $0
   i32.const 8
   i32.lt_s
   if
    local.get $1
    local.get $11
    local.get $0
    i64.extend_i32_s
    i64.const 3
    i64.shl
    i64.shr_u
    i64.const 255
    i64.and
    i64.xor
    i64.const 1099511628211
    i64.mul
    local.set $1
    local.get $0
    i32.const 1
    i32.add
    local.set $0
    br $for-loop|09
   end
  end
  i32.const 5732
  i64.load32_s
  local.set $11
  i32.const 0
  local.set $0
  loop $for-loop|010
   local.get $0
   i32.const 8
   i32.lt_s
   if
    local.get $1
    local.get $11
    local.get $0
    i64.extend_i32_s
    i64.const 3
    i64.shl
    i64.shr_u
    i64.const 255
    i64.and
    i64.xor
    i64.const 1099511628211
    i64.mul
    local.set $1
    local.get $0
    i32.const 1
    i32.add
    local.set $0
    br $for-loop|010
   end
  end
  i32.const 9728
  i64.load32_s
  local.set $11
  i32.const 0
  local.set $0
  loop $for-loop|011
   local.get $0
   i32.const 8
   i32.lt_s
   if
    local.get $1
    local.get $11
    local.get $0
    i64.extend_i32_s
    i64.const 3
    i64.shl
    i64.shr_u
    i64.const 255
    i64.and
    i64.xor
    i64.const 1099511628211
    i64.mul
    local.set $1
    local.get $0
    i32.const 1
    i32.add
    local.set $0
    br $for-loop|011
   end
  end
  local.get $3
  i32.const 4
  i32.add
  i64.load32_s
  local.set $11
  i32.const 0
  local.set $0
  loop $for-loop|012
   local.get $0
   i32.const 8
   i32.lt_s
   if
    local.get $1
    local.get $11
    local.get $0
    i64.extend_i32_s
    i64.const 3
    i64.shl
    i64.shr_u
    i64.const 255
    i64.and
    i64.xor
    i64.const 1099511628211
    i64.mul
    local.set $1
    local.get $0
    i32.const 1
    i32.add
    local.set $0
    br $for-loop|012
   end
  end
  local.get $3
  i32.const 8
  i32.add
  i64.load32_s
  local.set $11
  i32.const 0
  local.set $0
  loop $for-loop|013
   local.get $0
   i32.const 8
   i32.lt_s
   if
    local.get $1
    local.get $11
    local.get $0
    i64.extend_i32_s
    i64.const 3
    i64.shl
    i64.shr_u
    i64.const 255
    i64.and
    i64.xor
    i64.const 1099511628211
    i64.mul
    local.set $1
    local.get $0
    i32.const 1
    i32.add
    local.set $0
    br $for-loop|013
   end
  end
  local.get $3
  i32.const 12
  i32.add
  i64.load32_s
  local.set $11
  i32.const 0
  local.set $0
  loop $for-loop|014
   local.get $0
   i32.const 8
   i32.lt_s
   if
    local.get $1
    local.get $11
    local.get $0
    i64.extend_i32_s
    i64.const 3
    i64.shl
    i64.shr_u
    i64.const 255
    i64.and
    i64.xor
    i64.const 1099511628211
    i64.mul
    local.set $1
    local.get $0
    i32.const 1
    i32.add
    local.set $0
    br $for-loop|014
   end
  end
  local.get $3
  i32.const 16
  i32.add
  local.set $5
  i32.const 0
  local.set $0
  loop $while-continue|00
   local.get $2
   local.get $5
   i32.add
   i32.load8_u
   local.tee $3
   if
    local.get $3
    i64.extend_i32_u
    local.set $11
    i32.const 0
    local.set $3
    loop $for-loop|01
     local.get $3
     i32.const 8
     i32.lt_s
     if
      local.get $1
      local.get $11
      local.get $3
      i64.extend_i32_s
      i64.const 3
      i64.shl
      i64.shr_u
      i64.const 255
      i64.and
      i64.xor
      i64.const 1099511628211
      i64.mul
      local.set $1
      local.get $3
      i32.const 1
      i32.add
      local.set $3
      br $for-loop|01
     end
    end
    local.get $2
    i32.const 1
    i32.add
    local.set $2
    br $while-continue|00
   end
  end
  loop $for-loop|00
   local.get $0
   i32.const 8
   i32.lt_s
   if
    local.get $1
    i64.const 255
    local.get $0
    i64.extend_i32_s
    i64.const 3
    i64.shl
    i64.shr_u
    i64.const 255
    i64.and
    i64.xor
    i64.const 1099511628211
    i64.mul
    local.set $1
    local.get $0
    i32.const 1
    i32.add
    local.set $0
    br $for-loop|00
   end
  end
  local.get $4
  i32.const 4
  i32.add
  i64.load32_s
  local.set $11
  i32.const 0
  local.set $0
  loop $for-loop|015
   local.get $0
   i32.const 8
   i32.lt_s
   if
    local.get $1
    local.get $11
    local.get $0
    i64.extend_i32_s
    i64.const 3
    i64.shl
    i64.shr_u
    i64.const 255
    i64.and
    i64.xor
    i64.const 1099511628211
    i64.mul
    local.set $1
    local.get $0
    i32.const 1
    i32.add
    local.set $0
    br $for-loop|015
   end
  end
  local.get $4
  i32.const 8
  i32.add
  i64.load32_s
  local.set $11
  i32.const 0
  local.set $0
  loop $for-loop|016
   local.get $0
   i32.const 8
   i32.lt_s
   if
    local.get $1
    local.get $11
    local.get $0
    i64.extend_i32_s
    i64.const 3
    i64.shl
    i64.shr_u
    i64.const 255
    i64.and
    i64.xor
    i64.const 1099511628211
    i64.mul
    local.set $1
    local.get $0
    i32.const 1
    i32.add
    local.set $0
    br $for-loop|016
   end
  end
  local.get $4
  i32.const 12
  i32.add
  i64.load32_s
  local.set $11
  i32.const 0
  local.set $0
  loop $for-loop|017
   local.get $0
   i32.const 8
   i32.lt_s
   if
    local.get $1
    local.get $11
    local.get $0
    i64.extend_i32_s
    i64.const 3
    i64.shl
    i64.shr_u
    i64.const 255
    i64.and
    i64.xor
    i64.const 1099511628211
    i64.mul
    local.set $1
    local.get $0
    i32.const 1
    i32.add
    local.set $0
    br $for-loop|017
   end
  end
  local.get $4
  i32.const 16
  i32.add
  local.set $4
  i32.const 0
  local.set $0
  i32.const 0
  local.set $3
  loop $while-continue|02
   local.get $3
   local.get $4
   i32.add
   i32.load8_u
   local.tee $2
   if
    local.get $2
    i64.extend_i32_u
    local.set $11
    i32.const 0
    local.set $2
    loop $for-loop|018
     local.get $2
     i32.const 8
     i32.lt_s
     if
      local.get $1
      local.get $11
      local.get $2
      i64.extend_i32_s
      i64.const 3
      i64.shl
      i64.shr_u
      i64.const 255
      i64.and
      i64.xor
      i64.const 1099511628211
      i64.mul
      local.set $1
      local.get $2
      i32.const 1
      i32.add
      local.set $2
      br $for-loop|018
     end
    end
    local.get $3
    i32.const 1
    i32.add
    local.set $3
    br $while-continue|02
   end
  end
  loop $for-loop|0019
   local.get $0
   i32.const 8
   i32.lt_s
   if
    local.get $1
    i64.const 255
    local.get $0
    i64.extend_i32_s
    i64.const 3
    i64.shl
    i64.shr_u
    i64.const 255
    i64.and
    i64.xor
    i64.const 1099511628211
    i64.mul
    local.set $1
    local.get $0
    i32.const 1
    i32.add
    local.set $0
    br $for-loop|0019
   end
  end
  local.get $1
 )
 (func $products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/chimera_jspy_bench/dhrystone_as/dhrystone_loop
  (local $0 i32)
  (local $1 i32)
  (local $2 i32)
  (local $3 i32)
  (local $4 i32)
  (local $5 i32)
  (local $6 i32)
  (local $7 i32)
  (local $8 i32)
  (local $9 i32)
  i32.const 1
  local.set $1
  loop $for-loop|0
   local.get $1
   i32.const 200
   i32.le_s
   if
    i32.const 1552
    i32.const 65
    i32.store
    i32.const 1548
    i32.const 0
    i32.store
    i32.const 1548
    i32.const 1548
    i32.load
    i32.const 1552
    i32.load
    i32.const 65
    i32.eq
    i32.or
    i32.store
    i32.const 1556
    i32.const 66
    i32.store
    i32.const 2
    local.set $6
    i32.const 3
    local.set $2
    i32.const 0
    local.set $3
    loop $while-continue|0
     local.get $3
     i32.const 1312
     i32.add
     local.get $3
     i32.const 16446
     i32.add
     i32.load8_u
     local.tee $0
     i32.store8
     local.get $0
     if
      local.get $3
      i32.const 1
      i32.add
      local.set $3
      br $while-continue|0
     end
    end
    i32.const 1
    local.set $5
    i32.const 2
    local.set $0
    i32.const 0
    local.set $3
    loop $while-continue|01
     local.get $0
     i32.const 2
     i32.le_s
     if
      local.get $0
      i32.const 1280
      i32.add
      i32.load8_u
      local.tee $7
      local.get $0
      i32.const 1313
      i32.add
      i32.load8_u
      i32.ne
      if (result i32)
       i32.const 0
      else
       i32.const 1552
       local.get $7
       i32.store
       i32.const 1
      end
      i32.eqz
      if
       i32.const 65
       local.set $3
       local.get $0
       i32.const 1
       i32.add
       local.set $0
      end
      br $while-continue|01
     end
    end
    i32.const 7
    local.get $0
    local.get $3
    i32.const 90
    i32.lt_u
    local.get $3
    i32.const 87
    i32.ge_u
    i32.and
    select
    local.set $0
    i32.const 1548
    local.get $3
    i32.const 82
    i32.eq
    if (result i32)
     i32.const 1
    else
     i32.const 0
     local.set $3
     loop $while-continue|013
      local.get $3
      i32.const 1280
      i32.add
      i32.load8_u
      local.tee $7
      local.get $3
      i32.const 1312
      i32.add
      i32.load8_u
      local.tee $8
      i32.sub
      local.set $9
      local.get $7
      i32.eqz
      local.get $7
      local.get $8
      i32.ne
      i32.or
      i32.eqz
      if
       local.get $3
       i32.const 1
       i32.add
       local.set $3
       br $while-continue|013
      end
     end
     local.get $9
     i32.const 0
     i32.gt_s
     if (result i32)
      i32.const 1544
      local.get $0
      i32.const 7
      i32.add
      i32.store
      i32.const 1
     else
      i32.const 0
     end
    end
    i32.eqz
    i32.store
    loop $while-continue|1
     local.get $6
     i32.const 3
     i32.lt_s
     if
      i32.const 1352
      local.get $6
      i32.const 5
      i32.mul
      i32.const 3
      i32.sub
      i32.store
      i32.const 1352
      local.get $6
      i32.const 5
      i32.add
      i32.store
      i32.const 1352
      i32.load
      local.set $4
      local.get $6
      i32.const 1
      i32.add
      local.set $6
      br $while-continue|1
     end
    end
    local.get $6
    i32.const 5
    i32.add
    local.tee $3
    i32.const 2
    i32.shl
    local.tee $0
    i32.const 2048
    i32.add
    local.tee $7
    local.get $4
    i32.store
    local.get $0
    i32.const 2052
    i32.add
    local.get $7
    i32.load
    i32.store
    local.get $0
    i32.const 2168
    i32.add
    local.get $3
    i32.store
    local.get $3
    local.set $0
    loop $for-loop|00
     local.get $0
     local.get $3
     i32.const 1
     i32.add
     i32.le_s
     if
      local.get $3
      i32.const 50
      i32.mul
      local.get $0
      i32.add
      i32.const 2
      i32.shl
      i32.const 4096
      i32.add
      local.get $3
      i32.store
      local.get $0
      i32.const 1
      i32.add
      local.set $0
      br $for-loop|00
     end
    end
    local.get $3
    i32.const 50
    i32.mul
    local.get $3
    i32.add
    i32.const 2
    i32.shl
    local.tee $0
    i32.const 4092
    i32.add
    local.tee $7
    local.get $7
    i32.load
    i32.const 1
    i32.add
    i32.store
    local.get $0
    i32.const 8096
    i32.add
    local.get $3
    i32.const 2
    i32.shl
    i32.const 2048
    i32.add
    i32.load
    i32.store
    i32.const 1544
    i32.const 5
    i32.store
    i32.const 0
    local.set $0
    i32.const 1536
    i32.load
    local.tee $3
    i32.load
    local.set $7
    loop $for-loop|01
     local.get $0
     i32.const 48
     i32.lt_u
     if
      local.get $0
      local.get $7
      i32.add
      local.get $0
      local.get $3
      i32.add
      i32.load
      i32.store
      local.get $0
      i32.const 4
      i32.add
      local.set $0
      br $for-loop|01
     end
    end
    local.get $3
    i32.const 12
    i32.add
    local.tee $0
    i32.const 5
    i32.store
    local.get $7
    i32.const 12
    i32.add
    local.get $0
    i32.load
    i32.store
    local.get $7
    local.get $3
    i32.load
    i32.store
    i32.const 1536
    i32.load
    local.tee $0
    if
     local.get $7
     local.get $0
     i32.load
     i32.store
    end
    local.get $0
    i32.const 12
    i32.add
    i32.const 1544
    i32.load
    i32.const 12
    i32.add
    i32.store
    local.get $7
    i32.const 4
    i32.add
    i32.load
    if
     local.get $3
     i32.load
     local.set $7
     i32.const 0
     local.set $0
     loop $for-loop|002
      local.get $0
      i32.const 48
      i32.lt_u
      if
       local.get $0
       local.get $3
       i32.add
       local.get $0
       local.get $7
       i32.add
       i32.load
       i32.store
       local.get $0
       i32.const 4
       i32.add
       local.set $0
       br $for-loop|002
      end
     end
    else
     local.get $7
     i32.const 12
     i32.add
     i32.const 6
     i32.store
     local.get $7
     i32.const 8
     i32.add
     local.tee $0
     local.get $3
     i32.const 8
     i32.add
     i32.load
     local.tee $8
     i32.store
     local.get $8
     i32.const 2
     i32.ne
     if
      local.get $0
      i32.const 3
      i32.store
     end
     local.get $8
     if
      local.get $8
      i32.const 1
      i32.eq
      if
       i32.const 1544
       i32.load
       i32.const 100
       i32.gt_s
       if
        local.get $0
        i32.const 0
        i32.store
       else
        local.get $0
        i32.const 3
        i32.store
       end
      else
       local.get $8
       i32.const 2
       i32.eq
       if
        local.get $0
        i32.const 1
        i32.store
       else
        local.get $8
        i32.const 4
        i32.eq
        if
         local.get $0
         i32.const 2
         i32.store
        end
       end
      end
     else
      local.get $0
      i32.const 0
      i32.store
     end
     local.get $7
     local.get $3
     i32.load
     i32.store
     local.get $7
     i32.const 12
     i32.add
     local.tee $0
     local.get $0
     i32.load
     i32.const 12
     i32.add
     i32.store
    end
    i32.const 1556
    i32.load
    local.set $0
    i32.const 65
    local.set $3
    loop $for-loop|2
     local.get $0
     local.get $3
     i32.ge_s
     if
      local.get $3
      i32.const 67
      i32.ne
      if (result i32)
       i32.const 0
      else
       i32.const 1552
       local.get $3
       i32.store
       i32.const 1
      end
      local.get $5
      i32.eq
      if
       i32.const 1356
       local.get $5
       i32.store
       i32.const 1356
       i32.const 0
       i32.store
       i32.const 1356
       i32.const 3
       i32.store
       i32.const 1356
       i32.const 0
       i32.store
       i32.const 1356
       i32.load
       local.set $5
       i32.const 0
       local.set $2
       loop $while-continue|02
        local.get $2
        i32.const 1312
        i32.add
        local.get $2
        i32.const 16477
        i32.add
        i32.load8_u
        local.tee $7
        i32.store8
        local.get $7
        if
         local.get $2
         i32.const 1
         i32.add
         local.set $2
         br $while-continue|02
        end
       end
       i32.const 1544
       local.get $1
       local.tee $2
       i32.store
      end
      local.get $3
      i32.const 1
      i32.add
      local.set $3
      br $for-loop|2
     end
    end
    i32.const 1348
    local.get $2
    local.get $6
    i32.mul
    local.get $4
    i32.div_s
    i32.store
    i32.const 1348
    i32.load
    i32.const 10
    i32.add
    local.set $0
    i32.const 1552
    i32.load
    i32.const 65
    i32.eq
    if
     i32.const 1348
     local.get $0
     i32.const 1
     i32.sub
     i32.const 1544
     i32.load
     i32.sub
     i32.store
    end
    i32.const 1348
    i32.load
    drop
    local.get $1
    i32.const 1
    i32.add
    local.set $1
    br $for-loop|0
   end
  end
 )
)
