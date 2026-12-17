(module
 (type $0 (func (param i32 i32) (result i32)))
 (type $1 (func (result i32)))
 (type $2 (func (param i32) (result i32)))
 (type $3 (func (result i64)))
 (memory $0 1 1)
 (data $0 (i32.const 16384) "50121234-874+122")
 (data $1 (i32.const 16400) "35.54400.1234500-110.700+0.64400")
 (data $2 (i32.const 16432) "5.500e+3-.123e-2-87e+832+0.6e-12")
 (data $3 (i32.const 16464) "T0.3e-1F-T.T++Tq1T3.4e4z34.0e-T^")
 (export "run_coremark" (func $products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/chimera_jspy_bench/coremark_as/run_coremark))
 (export "memory" (memory $0))
 (func $products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/chimera_jspy_bench/coremark_as/crcu16 (param $0 i32) (param $1 i32) (result i32)
  (local $2 i32)
  (local $3 i32)
  (local $4 i32)
  (local $5 i32)
  (local $6 i32)
  local.get $0
  i32.const 255
  i32.and
  local.set $2
  local.get $1
  i32.const 65535
  i32.and
  local.set $1
  loop $for-loop|0
   local.get $3
   i32.const 8
   i32.lt_s
   if
    local.get $2
    i32.const 1
    i32.and
    local.get $1
    i32.const 1
    i32.and
    i32.xor
    local.get $2
    i32.const 1
    i32.shr_s
    local.set $2
    i32.const 0
    local.set $4
    if (result i32)
     i32.const 1
     local.set $4
     local.get $1
     i32.const 16386
     i32.xor
    else
     local.get $1
    end
    i32.const 1
    i32.shr_s
    local.tee $1
    i32.const 32768
    i32.or
    local.get $1
    i32.const 32767
    i32.and
    local.get $4
    select
    local.set $1
    local.get $3
    i32.const 1
    i32.add
    local.set $3
    br $for-loop|0
   end
  end
  local.get $0
  i32.const 8
  i32.shr_s
  i32.const 255
  i32.and
  local.set $2
  local.get $1
  i32.const 65535
  i32.and
  local.set $0
  loop $for-loop|00
   local.get $5
   i32.const 8
   i32.lt_s
   if
    local.get $2
    i32.const 1
    i32.and
    local.get $0
    i32.const 1
    i32.and
    i32.xor
    local.get $2
    i32.const 1
    i32.shr_s
    local.set $2
    i32.const 0
    local.set $1
    if (result i32)
     i32.const 1
     local.set $1
     local.get $0
     i32.const 16386
     i32.xor
    else
     local.get $0
    end
    i32.const 1
    i32.shr_s
    local.tee $0
    i32.const 32768
    i32.or
    local.get $0
    i32.const 32767
    i32.and
    local.get $1
    select
    local.set $0
    local.get $5
    i32.const 1
    i32.add
    local.set $5
    br $for-loop|00
   end
  end
  local.get $0
 )
 (func $products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/chimera_jspy_bench/coremark_as/core_list_mergesort (param $0 i32) (param $1 i32) (result i32)
  (local $2 i32)
  (local $3 i32)
  (local $4 i32)
  (local $5 i32)
  (local $6 i32)
  (local $7 i32)
  (local $8 i32)
  (local $9 i32)
  (local $10 i32)
  (local $11 i32)
  (local $12 i32)
  i32.const 1
  local.set $7
  loop $while-continue|0 (result i32)
   local.get $0
   local.set $3
   i32.const 0
   local.set $0
   i32.const 0
   local.set $5
   i32.const 0
   local.set $9
   loop $while-continue|1
    local.get $3
    if
     local.get $9
     i32.const 1
     i32.add
     local.set $9
     local.get $3
     local.set $4
     i32.const 0
     local.set $8
     i32.const 0
     local.set $2
     loop $for-loop|2
      local.get $2
      local.get $7
      i32.lt_s
      if
       block $for-break2
        local.get $8
        i32.const 1
        i32.add
        local.set $8
        local.get $4
        i32.load
        local.tee $4
        i32.eqz
        br_if $for-break2
        local.get $2
        i32.const 1
        i32.add
        local.set $2
        br $for-loop|2
       end
      end
     end
     local.get $7
     local.set $6
     loop $while-continue|3
      local.get $8
      i32.const 0
      i32.gt_s
      if (result i32)
       i32.const 1
      else
       local.get $4
       i32.const 0
       i32.ne
       local.get $6
       i32.const 0
       i32.gt_s
       i32.and
      end
      if
       local.get $8
       if
        local.get $4
        i32.eqz
        local.get $6
        i32.eqz
        i32.or
        if
         local.get $3
         local.tee $2
         i32.load
         local.set $3
         local.get $8
         i32.const 1
         i32.sub
         local.set $8
        else
         local.get $1
         if (result i32)
          local.get $4
          i32.const 4
          i32.add
          i32.load
          local.set $2
          local.get $3
          i32.const 4
          i32.add
          i32.load
          call $products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/chimera_jspy_bench/coremark_as/calc_func
          local.get $2
          call $products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/chimera_jspy_bench/coremark_as/calc_func
          i32.sub
         else
          local.get $4
          i32.const 4
          i32.add
          i32.load
          local.tee $10
          i32.load16_s
          local.set $11
          local.get $3
          i32.const 4
          i32.add
          i32.load
          local.tee $12
          i32.load16_s
          local.set $2
          local.get $12
          local.get $2
          i32.const 65280
          i32.and
          local.get $2
          i32.const 8
          i32.shr_s
          i32.const 255
          i32.and
          i32.or
          i32.store16
          local.get $10
          local.get $11
          i32.const 65280
          i32.and
          local.get $11
          i32.const 8
          i32.shr_s
          i32.const 255
          i32.and
          i32.or
          i32.store16
          local.get $12
          i32.const 2
          i32.add
          i32.load16_s
          local.get $10
          i32.const 2
          i32.add
          i32.load16_s
          i32.sub
         end
         i32.const 0
         i32.le_s
         if
          local.get $3
          local.tee $2
          i32.load
          local.set $3
          local.get $8
          i32.const 1
          i32.sub
          local.set $8
         else
          local.get $4
          local.tee $2
          i32.load
          local.set $4
          local.get $6
          i32.const 1
          i32.sub
          local.set $6
         end
        end
       else
        local.get $4
        local.tee $2
        i32.load
        local.set $4
        local.get $6
        i32.const 1
        i32.sub
        local.set $6
       end
       local.get $5
       if
        local.get $5
        local.get $2
        i32.store
       else
        local.get $2
        local.set $0
       end
       local.get $2
       local.set $5
       br $while-continue|3
      end
     end
     local.get $4
     local.set $3
     br $while-continue|1
    end
   end
   local.get $5
   i32.const 0
   i32.store
   local.get $9
   i32.const 1
   i32.le_s
   if (result i32)
    local.get $0
   else
    local.get $7
    i32.const 1
    i32.shl
    local.set $7
    br $while-continue|0
   end
  end
 )
 (func $products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/chimera_jspy_bench/coremark_as/core_state_transition (result i32)
  (local $0 i32)
  (local $1 i32)
  (local $2 i32)
  i32.const 1856
  i32.load
  local.set $2
  loop $while-continue|0
   local.get $1
   i32.const 1
   i32.ne
   if
    block $while-break|0
     local.get $2
     i32.const 1024
     i32.add
     i32.load8_u
     local.tee $0
     i32.eqz
     br_if $while-break|0
     local.get $0
     i32.const 44
     i32.eq
     if
      local.get $2
      i32.const 1
      i32.add
      local.set $2
      br $while-break|0
     end
     local.get $1
     if
      local.get $1
      i32.const 2
      i32.eq
      if (result i32)
       i32.const 1832
       i32.const 1832
       i32.load
       i32.const 1
       i32.add
       i32.store
       local.get $0
       i32.const 57
       i32.le_u
       local.get $0
       i32.const 48
       i32.ge_u
       i32.and
       if (result i32)
        i32.const 4
       else
        i32.const 5
        i32.const 1
        local.get $0
        i32.const 46
        i32.eq
        select
       end
      else
       local.get $1
       i32.const 4
       i32.eq
       if (result i32)
        local.get $0
        i32.const 46
        i32.eq
        if (result i32)
         i32.const 1840
         i32.const 1840
         i32.load
         i32.const 1
         i32.add
         i32.store
         i32.const 5
        else
         local.get $0
         i32.const 57
         i32.le_u
         local.get $0
         i32.const 48
         i32.ge_u
         i32.and
         if (result i32)
          local.get $1
         else
          i32.const 1840
          i32.const 1840
          i32.load
          i32.const 1
          i32.add
          i32.store
          i32.const 1
         end
        end
       else
        local.get $1
        i32.const 5
        i32.eq
        if (result i32)
         local.get $0
         i32.const 101
         i32.eq
         local.get $0
         i32.const 69
         i32.eq
         i32.or
         if (result i32)
          i32.const 1844
          i32.const 1844
          i32.load
          i32.const 1
          i32.add
          i32.store
          i32.const 3
         else
          local.get $0
          i32.const 57
          i32.le_u
          local.get $0
          i32.const 48
          i32.ge_u
          i32.and
          if (result i32)
           local.get $1
          else
           i32.const 1844
           i32.const 1844
           i32.load
           i32.const 1
           i32.add
           i32.store
           i32.const 1
          end
         end
        else
         local.get $1
         i32.const 3
         i32.eq
         if (result i32)
          i32.const 1836
          i32.const 1836
          i32.load
          i32.const 1
          i32.add
          i32.store
          i32.const 6
          i32.const 1
          local.get $0
          i32.const 45
          i32.eq
          local.get $0
          i32.const 43
          i32.eq
          i32.or
          select
         else
          local.get $1
          i32.const 6
          i32.eq
          if (result i32)
           i32.const 1848
           i32.const 1848
           i32.load
           i32.const 1
           i32.add
           i32.store
           i32.const 7
           i32.const 1
           local.get $0
           i32.const 57
           i32.le_u
           local.get $0
           i32.const 48
           i32.ge_u
           i32.and
           select
          else
           local.get $1
           i32.const 7
           i32.eq
           if (result i32)
            local.get $0
            i32.const 57
            i32.le_u
            local.get $0
            i32.const 48
            i32.ge_u
            i32.and
            if (result i32)
             local.get $1
            else
             i32.const 1828
             i32.const 1828
             i32.load
             i32.const 1
             i32.add
             i32.store
             i32.const 1
            end
           else
            local.get $1
           end
          end
         end
        end
       end
      end
      local.set $1
     else
      local.get $0
      i32.const 57
      i32.le_u
      local.get $0
      i32.const 48
      i32.ge_u
      i32.and
      if (result i32)
       i32.const 4
      else
       local.get $0
       i32.const 45
       i32.eq
       local.get $0
       i32.const 43
       i32.eq
       i32.or
       if (result i32)
        i32.const 2
       else
        local.get $0
        i32.const 46
        i32.eq
        if (result i32)
         i32.const 5
        else
         i32.const 1828
         i32.const 1828
         i32.load
         i32.const 1
         i32.add
         i32.store
         i32.const 1
        end
       end
      end
      local.set $1
      i32.const 1824
      i32.const 1824
      i32.load
      i32.const 1
      i32.add
      i32.store
     end
     local.get $2
     i32.const 1
     i32.add
     local.set $2
     br $while-continue|0
    end
   end
  end
  i32.const 1856
  local.get $2
  i32.store
  local.get $1
 )
 (func $products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/chimera_jspy_bench/coremark_as/core_bench_list (param $0 i32) (result i32)
  (local $1 i32)
  (local $2 i32)
  (local $3 i32)
  (local $4 i32)
  (local $5 i32)
  (local $6 i32)
  (local $7 i32)
  (local $8 i32)
  (local $9 i32)
  i32.const 8208
  i32.load
  local.set $1
  i32.const 8200
  i32.load
  local.set $9
  i32.const 2824
  i32.const 0
  i32.store16
  i32.const 2826
  local.get $0
  i32.store16
  loop $for-loop|0
   local.get $6
   local.get $9
   i32.lt_s
   if
    i32.const 2824
    local.get $6
    i32.const 255
    i32.and
    i32.store16
    local.get $1
    local.set $2
    i32.const 2826
    i32.load16_s
    local.tee $4
    i32.const 0
    i32.ge_s
    if
     loop $while-continue|0
      local.get $2
      if (result i32)
       local.get $2
       i32.const 4
       i32.add
       i32.load
       i32.const 2
       i32.add
       i32.load16_s
       local.get $4
       i32.ne
      else
       i32.const 0
      end
      if
       local.get $2
       i32.load
       local.set $2
       br $while-continue|0
      end
     end
    else
     i32.const 2824
     i32.load16_s
     local.set $4
     loop $while-continue|1
      local.get $2
      if (result i32)
       local.get $2
       i32.const 4
       i32.add
       i32.load
       i32.load16_s
       i32.const 255
       i32.and
       local.get $4
       i32.ne
      else
       i32.const 0
      end
      if
       local.get $2
       i32.load
       local.set $2
       br $while-continue|1
      end
     end
    end
    local.get $2
    local.set $5
    i32.const 0
    local.set $2
    loop $while-continue|00
     local.get $1
     if
      local.get $1
      i32.load
      local.get $1
      local.get $2
      i32.store
      local.get $1
      local.set $2
      local.set $1
      br $while-continue|00
     end
    end
    local.get $2
    local.set $1
    local.get $5
    if
     local.get $7
     i32.const 1
     i32.add
     i32.const 65535
     i32.and
     local.set $7
     local.get $5
     i32.const 4
     i32.add
     i32.load
     i32.load16_s
     local.tee $2
     i32.const 1
     i32.and
     if
      local.get $3
      local.get $2
      i32.const 9
      i32.shr_s
      i32.const 1
      i32.and
      i32.add
      i32.const 65535
      i32.and
      local.set $3
     end
     local.get $5
     i32.load
     local.tee $2
     if
      local.get $5
      local.get $2
      i32.load
      i32.store
      local.get $2
      local.get $1
      i32.load
      i32.store
      local.get $1
      local.get $2
      i32.store
     end
    else
     local.get $8
     i32.const 1
     i32.add
     i32.const 65535
     i32.and
     local.set $8
     local.get $3
     local.get $1
     i32.load
     i32.const 4
     i32.add
     i32.load
     i32.load16_s
     i32.const 8
     i32.shr_s
     i32.const 1
     i32.and
     i32.add
     i32.const 65535
     i32.and
     local.set $3
    end
    i32.const 2826
    i32.load16_s
    local.tee $2
    i32.const 0
    i32.ge_s
    if
     i32.const 2826
     local.get $2
     i32.const 1
     i32.add
     i32.store16
    end
    local.get $6
    i32.const 1
    i32.add
    local.set $6
    br $for-loop|0
   end
  end
  local.get $3
  local.get $7
  i32.const 2
  i32.shl
  i32.add
  local.get $8
  i32.sub
  i32.const 65535
  i32.and
  local.set $3
  local.get $0
  i32.const 0
  i32.gt_s
  if
   local.get $1
   i32.const 1
   call $products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/chimera_jspy_bench/coremark_as/core_list_mergesort
   local.set $1
  end
  local.get $1
  i32.load
  local.tee $0
  i32.load
  local.set $4
  local.get $0
  i32.const 4
  i32.add
  local.tee $2
  i32.load
  local.set $5
  local.get $2
  local.get $4
  i32.const 4
  i32.add
  local.tee $2
  i32.load
  i32.store
  local.get $2
  local.get $5
  i32.store
  local.get $0
  local.get $4
  i32.load
  i32.store
  local.get $4
  i32.const 0
  i32.store
  local.get $1
  local.set $0
  i32.const 2826
  i32.load16_s
  local.tee $2
  i32.const 0
  i32.ge_s
  if
   loop $while-continue|01
    local.get $0
    if (result i32)
     local.get $0
     i32.const 4
     i32.add
     i32.load
     i32.const 2
     i32.add
     i32.load16_s
     local.get $2
     i32.ne
    else
     i32.const 0
    end
    if
     local.get $0
     i32.load
     local.set $0
     br $while-continue|01
    end
   end
  else
   i32.const 2824
   i32.load16_s
   local.set $2
   loop $while-continue|12
    local.get $0
    if (result i32)
     local.get $0
     i32.const 4
     i32.add
     i32.load
     i32.load16_s
     i32.const 255
     i32.and
     local.get $2
     i32.ne
    else
     i32.const 0
    end
    if
     local.get $0
     i32.load
     local.set $0
     br $while-continue|12
    end
   end
  end
  local.get $0
  if (result i32)
   local.get $0
  else
   local.get $1
   i32.load
  end
  local.set $2
  loop $while-continue|13
   local.get $2
   if
    local.get $1
    i32.const 4
    i32.add
    i32.load
    i32.load16_u
    local.get $3
    call $products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/chimera_jspy_bench/coremark_as/crcu16
    local.set $3
    local.get $2
    i32.load
    local.set $2
    br $while-continue|13
   end
  end
  local.get $4
  i32.const 4
  i32.add
  local.tee $0
  i32.load
  local.set $2
  local.get $0
  local.get $1
  i32.load
  local.tee $0
  i32.const 4
  i32.add
  local.tee $5
  i32.load
  i32.store
  local.get $5
  local.get $2
  i32.store
  local.get $4
  local.get $0
  i32.load
  i32.store
  local.get $0
  local.get $4
  i32.store
  local.get $1
  i32.const 0
  call $products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/chimera_jspy_bench/coremark_as/core_list_mergesort
  local.tee $0
  i32.load
  local.set $2
  loop $while-continue|2
   local.get $2
   if
    local.get $0
    i32.const 4
    i32.add
    i32.load
    i32.load16_u
    local.get $3
    call $products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/chimera_jspy_bench/coremark_as/crcu16
    local.set $3
    local.get $2
    i32.load
    local.set $2
    br $while-continue|2
   end
  end
  i32.const 8208
  local.get $0
  i32.store
  local.get $3
 )
 (func $products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/chimera_jspy_bench/coremark_as/calc_func (param $0 i32) (result i32)
  (local $1 i32)
  (local $2 i32)
  (local $3 i32)
  (local $4 i32)
  (local $5 i32)
  (local $6 i32)
  (local $7 i32)
  (local $8 i32)
  (local $9 i32)
  (local $10 i32)
  (local $11 i32)
  local.get $0
  i32.load16_s
  local.tee $2
  i32.const 7
  i32.shr_s
  i32.const 1
  i32.and
  if
   local.get $2
   i32.const 127
   i32.and
   return
  end
  local.get $2
  i32.const 3
  i32.shr_s
  i32.const 15
  i32.and
  local.tee $3
  i32.const 4
  i32.shl
  local.get $3
  i32.or
  local.set $6
  local.get $2
  i32.const 7
  i32.and
  local.tee $3
  if
   local.get $3
   i32.const 1
   i32.eq
   if
    i32.const 8216
    i32.load
    local.set $1
    i32.const 8212
    i32.load
    local.get $6
    i32.const 16
    i32.shl
    i32.const 16
    i32.shr_s
    call $products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/chimera_jspy_bench/coremark_as/matrix_test
    i32.const 65535
    i32.and
    local.get $1
    call $products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/chimera_jspy_bench/coremark_as/crcu16
    i32.const 16
    i32.shl
    i32.const 16
    i32.shr_s
    local.set $1
    i32.const 8224
    i32.load
    i32.eqz
    if
     i32.const 8224
     local.get $1
     i32.const 65535
     i32.and
     i32.store
    end
   else
    local.get $2
    local.set $1
   end
  else
   i32.const 8204
   i32.load
   local.set $11
   i32.const 8192
   i32.load
   i32.const 8196
   i32.load
   local.set $4
   i32.const 34
   local.get $6
   local.get $6
   i32.const 34
   i32.lt_s
   select
   local.set $10
   i32.const 8216
   i32.load
   local.set $9
   loop $for-loop|0
    local.get $7
    i32.const 8
    i32.lt_s
    if
     local.get $7
     i32.const 2
     i32.shl
     local.tee $3
     i32.const 1792
     i32.add
     i32.const 0
     i32.store
     local.get $3
     i32.const 1824
     i32.add
     i32.const 0
     i32.store
     local.get $7
     i32.const 1
     i32.add
     local.set $7
     br $for-loop|0
    end
   end
   i32.const 255
   i32.and
   local.set $6
   local.get $4
   i32.const 255
   i32.and
   local.set $5
   i32.const 1856
   i32.const 0
   i32.store
   loop $while-continue|1
    i32.const 1856
    i32.load
    i32.const 1024
    i32.add
    i32.load8_u
    if
     call $products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/chimera_jspy_bench/coremark_as/core_state_transition
     i32.const 2
     i32.shl
     i32.const 1792
     i32.add
     local.tee $3
     local.get $3
     i32.load
     i32.const 1
     i32.add
     i32.store
     br $while-continue|1
    end
   end
   loop $while-continue|2
    local.get $1
    local.get $11
    i32.lt_s
    if
     local.get $1
     i32.const 1024
     i32.add
     local.tee $4
     i32.load8_u
     local.tee $3
     i32.const 44
     i32.ne
     if
      local.get $4
      local.get $3
      local.get $6
      i32.xor
      i32.store8
     end
     local.get $1
     local.get $10
     i32.add
     local.set $1
     br $while-continue|2
    end
   end
   i32.const 1856
   i32.const 0
   i32.store
   loop $while-continue|3
    i32.const 1856
    i32.load
    i32.const 1024
    i32.add
    i32.load8_u
    if
     call $products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/chimera_jspy_bench/coremark_as/core_state_transition
     i32.const 2
     i32.shl
     i32.const 1792
     i32.add
     local.tee $1
     local.get $1
     i32.load
     i32.const 1
     i32.add
     i32.store
     br $while-continue|3
    end
   end
   i32.const 0
   local.set $1
   loop $while-continue|4
    local.get $1
    local.get $11
    i32.lt_s
    if
     local.get $1
     i32.const 1024
     i32.add
     local.tee $4
     i32.load8_u
     local.tee $3
     i32.const 44
     i32.ne
     if
      local.get $4
      local.get $3
      local.get $5
      i32.xor
      i32.store8
     end
     local.get $1
     local.get $10
     i32.add
     local.set $1
     br $while-continue|4
    end
   end
   loop $for-loop|5
    local.get $8
    i32.const 8
    i32.lt_s
    if
     local.get $8
     i32.const 2
     i32.shl
     local.tee $3
     i32.const 1824
     i32.add
     i32.load
     local.tee $1
     i32.const 16
     i32.shr_u
     local.get $1
     i32.const 65535
     i32.and
     local.get $3
     i32.const 1792
     i32.add
     i32.load
     local.tee $1
     i32.const 16
     i32.shr_u
     local.get $1
     i32.const 65535
     i32.and
     local.get $9
     call $products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/chimera_jspy_bench/coremark_as/crcu16
     call $products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/chimera_jspy_bench/coremark_as/crcu16
     call $products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/chimera_jspy_bench/coremark_as/crcu16
     call $products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/chimera_jspy_bench/coremark_as/crcu16
     local.set $9
     local.get $8
     i32.const 1
     i32.add
     local.set $8
     br $for-loop|5
    end
   end
   local.get $9
   i32.const 16
   i32.shl
   i32.const 16
   i32.shr_s
   local.set $1
   i32.const 8228
   i32.load
   i32.eqz
   if
    i32.const 8228
    local.get $1
    i32.const 65535
    i32.and
    i32.store
   end
  end
  i32.const 8216
  local.get $1
  i32.const 65535
  i32.and
  i32.const 8216
  i32.load
  call $products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/chimera_jspy_bench/coremark_as/crcu16
  i32.store
  local.get $0
  local.get $1
  i32.const 127
  i32.and
  local.tee $0
  local.get $2
  i32.const 65280
  i32.and
  i32.const 128
  i32.or
  i32.or
  i32.store16
  local.get $0
 )
 (func $products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/chimera_jspy_bench/coremark_as/run_coremark (result i64)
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
  (local $10 i32)
  i32.const 8192
  i32.const 0
  i32.store
  i32.const 8196
  i32.const 0
  i32.store
  i32.const 8200
  i32.const 102
  i32.store
  i32.const 8204
  i32.const 666
  i32.store
  i32.const 8216
  i32.const 0
  i32.store
  i32.const 8220
  i32.const 0
  i32.store
  i32.const 8224
  i32.const 0
  i32.store
  i32.const 8228
  i32.const 0
  i32.store
  i32.const 8208
  call $products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/chimera_jspy_bench/coremark_as/core_list_init
  i32.store
  i32.const 1
  local.set $6
  loop $while-continue|0
   local.get $3
   i32.const 666
   i32.lt_s
   if
    local.get $1
    i32.const 1
    i32.add
    local.tee $1
    local.get $1
    i32.mul
    i32.const 3
    i32.shl
    local.set $3
    br $while-continue|0
   end
  end
  local.get $1
  i32.const 1
  i32.sub
  local.tee $5
  local.get $5
  i32.mul
  local.set $3
  i32.const 0
  local.set $1
  loop $for-loop|1
   local.get $1
   local.get $3
   i32.lt_s
   if
    local.get $1
    i32.const 1
    i32.shl
    local.tee $4
    i32.const 4096
    i32.add
    i32.const 0
    i32.store16
    local.get $4
    i32.const 5120
    i32.add
    i32.const 0
    i32.store16
    local.get $1
    i32.const 2
    i32.shl
    i32.const 6144
    i32.add
    i32.const 0
    i32.store
    local.get $1
    i32.const 1
    i32.add
    local.set $1
    br $for-loop|1
   end
  end
  i32.const 1
  local.set $4
  i32.const 0
  local.set $1
  loop $for-loop|2
   local.get $1
   local.get $5
   i32.lt_s
   if
    i32.const 0
    local.set $3
    loop $for-loop|3
     local.get $3
     local.get $5
     i32.lt_s
     if
      local.get $1
      local.get $5
      i32.mul
      local.get $3
      i32.add
      i32.const 1
      i32.shl
      local.tee $9
      i32.const 5120
      i32.add
      local.get $4
      local.get $6
      i32.mul
      i32.const 65536
      i32.rem_s
      local.tee $6
      local.get $4
      i32.add
      i32.const 16
      i32.shl
      i32.const 16
      i32.shr_s
      i32.const 65535
      i32.and
      i32.const 16
      i32.shl
      i32.const 16
      i32.shr_s
      local.tee $10
      i32.store16
      local.get $9
      i32.const 4096
      i32.add
      local.get $4
      local.get $10
      i32.add
      i32.const 16
      i32.shl
      i32.const 16
      i32.shr_s
      i32.const 255
      i32.and
      i32.store16
      local.get $4
      i32.const 1
      i32.add
      local.set $4
      local.get $3
      i32.const 1
      i32.add
      local.set $3
      br $for-loop|3
     end
    end
    local.get $1
    i32.const 1
    i32.add
    local.set $1
    br $for-loop|2
   end
  end
  i32.const 8212
  local.get $5
  i32.store
  loop $while-continue|00
   local.get $0
   local.get $2
   i32.add
   i32.const 1
   i32.add
   i32.const 665
   i32.lt_s
   if
    local.get $2
    if
     i32.const 0
     local.set $1
     loop $for-loop|11
      local.get $1
      local.get $2
      i32.lt_s
      if
       local.get $0
       local.get $1
       i32.add
       i32.const 1024
       i32.add
       local.get $1
       local.get $7
       i32.add
       i32.load8_u
       i32.store8
       local.get $1
       i32.const 1
       i32.add
       local.set $1
       br $for-loop|11
      end
     end
     local.get $0
     local.get $2
     i32.add
     i32.const 1024
     i32.add
     i32.const 44
     i32.store8
     local.get $0
     local.get $2
     i32.const 1
     i32.add
     i32.add
     local.set $0
    end
    local.get $8
    i32.const 1
    i32.add
    i32.const 16
    i32.shl
    i32.const 16
    i32.shr_s
    local.tee $8
    i32.const 3
    i32.shr_s
    i32.const 3
    i32.and
    local.set $1
    local.get $8
    i32.const 7
    i32.and
    local.tee $2
    i32.const 2
    i32.le_u
    if (result i32)
     local.get $1
     i32.const 2
     i32.shl
     i32.const 16384
     i32.add
     local.set $7
     i32.const 4
    else
     local.get $2
     i32.const 4
     i32.le_u
     if (result i32)
      local.get $1
      i32.const 3
      i32.shl
      i32.const 16400
      i32.add
     else
      local.get $1
      i32.const 3
      i32.shl
      local.tee $1
      i32.const 16432
      i32.add
      local.get $1
      i32.const 16464
      i32.add
      local.get $2
      i32.const 6
      i32.le_u
      select
     end
     local.set $7
     i32.const 8
    end
    local.set $2
    br $while-continue|00
   end
  end
  loop $while-continue|2
   local.get $0
   i32.const 666
   i32.lt_s
   if
    local.get $0
    i32.const 1024
    i32.add
    i32.const 0
    i32.store8
    local.get $0
    i32.const 1
    i32.add
    local.set $0
    br $while-continue|2
   end
  end
  i32.const 8232
  i32.const 666
  i32.const 102
  i32.const 0
  i32.const 0
  i32.const 0
  call $products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/chimera_jspy_bench/coremark_as/crcu16
  call $products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/chimera_jspy_bench/coremark_as/crcu16
  call $products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/chimera_jspy_bench/coremark_as/crcu16
  call $products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/chimera_jspy_bench/coremark_as/crcu16
  local.tee $0
  i32.store
  i32.const 8216
  i32.const 1
  call $products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/chimera_jspy_bench/coremark_as/core_bench_list
  i32.const 8216
  i32.load
  call $products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/chimera_jspy_bench/coremark_as/crcu16
  i32.store
  i32.const 8216
  i32.const -1
  call $products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/chimera_jspy_bench/coremark_as/core_bench_list
  i32.const 8216
  i32.load
  call $products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/chimera_jspy_bench/coremark_as/crcu16
  local.tee $1
  i32.store
  i32.const 8220
  local.get $1
  i32.store
  i32.const 8220
  i32.load
  i32.const 65535
  i32.and
  local.tee $1
  i32.const 59156
  i32.ne
  local.get $0
  i32.const 65535
  i32.and
  local.tee $0
  i32.const 59893
  i32.ne
  i32.or
  i32.const 8224
  i32.load
  i32.const 65535
  i32.and
  local.tee $2
  i32.const 8151
  i32.ne
  i32.or
  i32.const 8228
  i32.load
  i32.const 65535
  i32.and
  local.tee $3
  i32.const 36410
  i32.ne
  i32.or
  if
   i64.const 0
   return
  end
  local.get $3
  i64.extend_i32_s
  local.get $0
  i64.extend_i32_s
  i64.const 48
  i64.shl
  local.get $1
  i64.extend_i32_s
  i64.const 32
  i64.shl
  i64.or
  local.get $2
  i64.extend_i32_s
  i64.const 16
  i64.shl
  i64.or
  i64.or
 )
 (func $products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/chimera_jspy_bench/coremark_as/matrix_test (param $0 i32) (param $1 i32) (result i32)
  (local $2 i32)
  (local $3 i32)
  (local $4 i32)
  (local $5 i32)
  (local $6 i32)
  (local $7 i32)
  (local $8 i32)
  (local $9 i32)
  (local $10 i32)
  (local $11 i32)
  (local $12 i32)
  (local $13 i32)
  local.get $1
  i32.const 61440
  i32.or
  i32.const 16
  i32.shl
  i32.const 16
  i32.shr_s
  local.set $5
  loop $for-loop|0
   local.get $0
   local.get $7
   i32.gt_s
   if
    i32.const 0
    local.set $4
    loop $for-loop|1
     local.get $0
     local.get $4
     i32.gt_s
     if
      local.get $0
      local.get $7
      i32.mul
      local.get $4
      i32.add
      i32.const 1
      i32.shl
      i32.const 4096
      i32.add
      local.tee $13
      local.get $13
      i32.load16_s
      local.get $1
      i32.add
      i32.store16
      local.get $4
      i32.const 1
      i32.add
      local.set $4
      br $for-loop|1
     end
    end
    local.get $7
    i32.const 1
    i32.add
    local.set $7
    br $for-loop|0
   end
  end
  loop $for-loop|00
   local.get $0
   local.get $8
   i32.gt_s
   if
    i32.const 0
    local.set $4
    loop $for-loop|11
     local.get $0
     local.get $4
     i32.gt_s
     if
      local.get $0
      local.get $8
      i32.mul
      local.get $4
      i32.add
      local.tee $7
      i32.const 2
      i32.shl
      i32.const 6144
      i32.add
      local.get $7
      i32.const 1
      i32.shl
      i32.const 4096
      i32.add
      i32.load16_s
      local.get $1
      i32.mul
      i32.store
      local.get $4
      i32.const 1
      i32.add
      local.set $4
      br $for-loop|11
     end
    end
    local.get $8
    i32.const 1
    i32.add
    local.set $8
    br $for-loop|00
   end
  end
  i32.const 0
  local.set $8
  loop $for-loop|01
   local.get $0
   local.get $8
   i32.gt_s
   if
    i32.const 0
    local.set $7
    loop $for-loop|12
     local.get $0
     local.get $7
     i32.gt_s
     if
      local.get $10
      local.get $0
      local.get $8
      i32.mul
      local.get $7
      i32.add
      i32.const 2
      i32.shl
      i32.const 6144
      i32.add
      i32.load
      local.tee $4
      i32.add
      local.tee $10
      local.get $5
      i32.gt_s
      if (result i32)
       i32.const 0
       local.set $10
       local.get $3
       i32.const 10
       i32.add
       i32.const 16
       i32.shl
       i32.const 16
       i32.shr_s
      else
       local.get $3
       local.get $2
       local.get $4
       i32.lt_s
       i32.add
       i32.const 16
       i32.shl
       i32.const 16
       i32.shr_s
      end
      local.set $3
      local.get $4
      local.set $2
      local.get $7
      i32.const 1
      i32.add
      local.set $7
      br $for-loop|12
     end
    end
    local.get $8
    i32.const 1
    i32.add
    local.set $8
    br $for-loop|01
   end
  end
  local.get $3
  i32.const 65535
  i32.and
  i32.const 0
  call $products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/chimera_jspy_bench/coremark_as/crcu16
  local.set $8
  loop $for-loop|02
   local.get $0
   local.get $6
   i32.gt_s
   if
    i32.const 0
    local.set $7
    i32.const 0
    local.set $4
    loop $for-loop|13
     local.get $0
     local.get $4
     i32.gt_s
     if
      local.get $7
      local.get $0
      local.get $6
      i32.mul
      local.get $4
      i32.add
      i32.const 1
      i32.shl
      i32.const 4096
      i32.add
      i32.load16_s
      local.get $4
      i32.const 1
      i32.shl
      i32.const 5120
      i32.add
      i32.load16_s
      i32.mul
      i32.add
      local.set $7
      local.get $4
      i32.const 1
      i32.add
      local.set $4
      br $for-loop|13
     end
    end
    local.get $6
    i32.const 2
    i32.shl
    i32.const 6144
    i32.add
    local.get $7
    i32.store
    local.get $6
    i32.const 1
    i32.add
    local.set $6
    br $for-loop|02
   end
  end
  i32.const 0
  local.set $7
  i32.const 0
  local.set $10
  i32.const 0
  local.set $3
  i32.const 0
  local.set $2
  loop $for-loop|03
   local.get $0
   local.get $7
   i32.gt_s
   if
    i32.const 0
    local.set $6
    loop $for-loop|14
     local.get $0
     local.get $6
     i32.gt_s
     if
      local.get $10
      local.get $0
      local.get $7
      i32.mul
      local.get $6
      i32.add
      i32.const 2
      i32.shl
      i32.const 6144
      i32.add
      i32.load
      local.tee $4
      i32.add
      local.tee $10
      local.get $5
      i32.gt_s
      if (result i32)
       i32.const 0
       local.set $10
       local.get $3
       i32.const 10
       i32.add
       i32.const 16
       i32.shl
       i32.const 16
       i32.shr_s
      else
       local.get $3
       local.get $2
       local.get $4
       i32.lt_s
       i32.add
       i32.const 16
       i32.shl
       i32.const 16
       i32.shr_s
      end
      local.set $3
      local.get $4
      local.set $2
      local.get $6
      i32.const 1
      i32.add
      local.set $6
      br $for-loop|14
     end
    end
    local.get $7
    i32.const 1
    i32.add
    local.set $7
    br $for-loop|03
   end
  end
  local.get $3
  i32.const 65535
  i32.and
  local.get $8
  call $products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/chimera_jspy_bench/coremark_as/crcu16
  local.set $8
  loop $for-loop|04
   local.get $0
   local.get $9
   i32.gt_s
   if
    i32.const 0
    local.set $4
    loop $for-loop|15
     local.get $0
     local.get $4
     i32.gt_s
     if
      i32.const 0
      local.set $7
      i32.const 0
      local.set $6
      loop $for-loop|2
       local.get $0
       local.get $6
       i32.gt_s
       if
        local.get $7
        local.get $0
        local.get $9
        i32.mul
        local.get $6
        i32.add
        i32.const 1
        i32.shl
        i32.const 4096
        i32.add
        i32.load16_s
        local.get $0
        local.get $6
        i32.mul
        local.get $4
        i32.add
        i32.const 1
        i32.shl
        i32.const 5120
        i32.add
        i32.load16_s
        i32.mul
        i32.add
        local.set $7
        local.get $6
        i32.const 1
        i32.add
        local.set $6
        br $for-loop|2
       end
      end
      local.get $0
      local.get $9
      i32.mul
      local.get $4
      i32.add
      i32.const 2
      i32.shl
      i32.const 6144
      i32.add
      local.get $7
      i32.store
      local.get $4
      i32.const 1
      i32.add
      local.set $4
      br $for-loop|15
     end
    end
    local.get $9
    i32.const 1
    i32.add
    local.set $9
    br $for-loop|04
   end
  end
  i32.const 0
  local.set $7
  i32.const 0
  local.set $9
  i32.const 0
  local.set $3
  i32.const 0
  local.set $2
  loop $for-loop|05
   local.get $0
   local.get $7
   i32.gt_s
   if
    i32.const 0
    local.set $6
    loop $for-loop|16
     local.get $0
     local.get $6
     i32.gt_s
     if
      local.get $9
      local.get $0
      local.get $7
      i32.mul
      local.get $6
      i32.add
      i32.const 2
      i32.shl
      i32.const 6144
      i32.add
      i32.load
      local.tee $4
      i32.add
      local.tee $9
      local.get $5
      i32.gt_s
      if (result i32)
       i32.const 0
       local.set $9
       local.get $3
       i32.const 10
       i32.add
       i32.const 16
       i32.shl
       i32.const 16
       i32.shr_s
      else
       local.get $3
       local.get $2
       local.get $4
       i32.lt_s
       i32.add
       i32.const 16
       i32.shl
       i32.const 16
       i32.shr_s
      end
      local.set $3
      local.get $4
      local.set $2
      local.get $6
      i32.const 1
      i32.add
      local.set $6
      br $for-loop|16
     end
    end
    local.get $7
    i32.const 1
    i32.add
    local.set $7
    br $for-loop|05
   end
  end
  local.get $3
  i32.const 65535
  i32.and
  local.get $8
  call $products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/chimera_jspy_bench/coremark_as/crcu16
  local.set $7
  loop $for-loop|06
   local.get $0
   local.get $11
   i32.gt_s
   if
    i32.const 0
    local.set $4
    loop $for-loop|17
     local.get $0
     local.get $4
     i32.gt_s
     if
      i32.const 0
      local.set $9
      i32.const 0
      local.set $6
      loop $for-loop|28
       local.get $0
       local.get $6
       i32.gt_s
       if
        local.get $9
        local.get $0
        local.get $11
        i32.mul
        local.get $6
        i32.add
        i32.const 1
        i32.shl
        i32.const 4096
        i32.add
        i32.load16_s
        local.get $0
        local.get $6
        i32.mul
        local.get $4
        i32.add
        i32.const 1
        i32.shl
        i32.const 5120
        i32.add
        i32.load16_s
        i32.mul
        local.tee $2
        i32.const 2
        i32.shr_s
        i32.const 15
        i32.and
        local.get $2
        i32.const 5
        i32.shr_s
        i32.const 127
        i32.and
        i32.mul
        i32.add
        local.set $9
        local.get $6
        i32.const 1
        i32.add
        local.set $6
        br $for-loop|28
       end
      end
      local.get $0
      local.get $11
      i32.mul
      local.get $4
      i32.add
      i32.const 2
      i32.shl
      i32.const 6144
      i32.add
      local.get $9
      i32.store
      local.get $4
      i32.const 1
      i32.add
      local.set $4
      br $for-loop|17
     end
    end
    local.get $11
    i32.const 1
    i32.add
    local.set $11
    br $for-loop|06
   end
  end
  i32.const 0
  local.set $8
  i32.const 0
  local.set $9
  i32.const 0
  local.set $4
  i32.const 0
  local.set $3
  loop $for-loop|07
   local.get $0
   local.get $8
   i32.gt_s
   if
    i32.const 0
    local.set $6
    loop $for-loop|18
     local.get $0
     local.get $6
     i32.gt_s
     if
      local.get $9
      local.get $0
      local.get $8
      i32.mul
      local.get $6
      i32.add
      i32.const 2
      i32.shl
      i32.const 6144
      i32.add
      i32.load
      local.tee $2
      i32.add
      local.tee $9
      local.get $5
      i32.gt_s
      if (result i32)
       i32.const 0
       local.set $9
       local.get $4
       i32.const 10
       i32.add
       i32.const 16
       i32.shl
       i32.const 16
       i32.shr_s
      else
       local.get $4
       local.get $2
       local.get $3
       i32.gt_s
       i32.add
       i32.const 16
       i32.shl
       i32.const 16
       i32.shr_s
      end
      local.set $4
      local.get $2
      local.set $3
      local.get $6
      i32.const 1
      i32.add
      local.set $6
      br $for-loop|18
     end
    end
    local.get $8
    i32.const 1
    i32.add
    local.set $8
    br $for-loop|07
   end
  end
  local.get $4
  i32.const 65535
  i32.and
  local.get $7
  call $products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/chimera_jspy_bench/coremark_as/crcu16
  i32.const 0
  local.get $1
  i32.sub
  i32.const 16
  i32.shl
  i32.const 16
  i32.shr_s
  local.set $3
  loop $for-loop|09
   local.get $0
   local.get $12
   i32.gt_s
   if
    i32.const 0
    local.set $1
    loop $for-loop|110
     local.get $0
     local.get $1
     i32.gt_s
     if
      local.get $0
      local.get $12
      i32.mul
      local.get $1
      i32.add
      i32.const 1
      i32.shl
      i32.const 4096
      i32.add
      local.tee $4
      local.get $4
      i32.load16_s
      local.get $3
      i32.add
      i32.store16
      local.get $1
      i32.const 1
      i32.add
      local.set $1
      br $for-loop|110
     end
    end
    local.get $12
    i32.const 1
    i32.add
    local.set $12
    br $for-loop|09
   end
  end
  i32.const 16
  i32.shl
  i32.const 16
  i32.shr_s
 )
 (func $products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/chimera_jspy_bench/coremark_as/core_list_init (result i32)
  (local $0 i32)
  (local $1 i32)
  (local $2 i32)
  i32.const 2832
  i32.const 1
  i32.store
  i32.const 2836
  i32.const 31
  i32.store
  i32.const 2048
  i32.const 0
  i32.store
  i32.const 2052
  i32.const 2560
  i32.store
  i32.const 2562
  i32.const 0
  i32.store16
  i32.const 2560
  i32.const 32896
  i32.store16
  i32.const 2818
  i32.const 32767
  i32.store16
  i32.const 2816
  i32.const 65535
  i32.store16
  i32.const 2836
  i32.load
  i32.const 2832
  i32.load
  local.tee $0
  i32.const 1
  i32.add
  i32.gt_s
  if
   i32.const 2832
   local.get $0
   i32.const 1
   i32.add
   i32.store
   local.get $0
   i32.const 2
   i32.shl
   i32.const 2560
   i32.add
   local.tee $2
   i32.const 2816
   i32.load16_s
   i32.store16
   local.get $2
   i32.const 2
   i32.add
   i32.const 2818
   i32.load16_s
   i32.store16
   local.get $0
   i32.const 3
   i32.shl
   i32.const 2048
   i32.add
   local.tee $0
   i32.const 2048
   i32.load
   i32.store
   local.get $0
   i32.const 4
   i32.add
   local.get $2
   i32.store
   i32.const 2048
   local.get $0
   i32.store
  end
  loop $for-loop|0
   local.get $1
   i32.const 31
   i32.lt_s
   if
    i32.const 2816
    local.get $1
    i32.const 7
    i32.and
    local.get $1
    i32.const 15
    i32.and
    i32.const 3
    i32.shl
    i32.or
    local.tee $0
    local.get $0
    i32.const 8
    i32.shl
    i32.or
    i32.store16
    i32.const 2836
    i32.load
    i32.const 2832
    i32.load
    local.tee $0
    i32.const 1
    i32.add
    i32.gt_s
    if
     i32.const 2832
     local.get $0
     i32.const 1
     i32.add
     i32.store
     local.get $0
     i32.const 2
     i32.shl
     i32.const 2560
     i32.add
     local.tee $2
     i32.const 2816
     i32.load16_s
     i32.store16
     local.get $2
     i32.const 2
     i32.add
     i32.const 2818
     i32.load16_s
     i32.store16
     local.get $0
     i32.const 3
     i32.shl
     i32.const 2048
     i32.add
     local.tee $0
     i32.const 2048
     i32.load
     i32.store
     local.get $0
     i32.const 4
     i32.add
     local.get $2
     i32.store
     i32.const 2048
     local.get $0
     i32.store
    end
    local.get $1
    i32.const 1
    i32.add
    local.set $1
    br $for-loop|0
   end
  end
  i32.const 2048
  i32.load
  local.set $0
  i32.const 1
  local.set $1
  loop $while-continue|1
   local.get $0
   i32.load
   if
    local.get $1
    i32.const 6
    i32.lt_s
    if
     local.get $0
     i32.const 4
     i32.add
     i32.load
     i32.const 2
     i32.add
     local.get $1
     i32.store16
     local.get $1
     i32.const 1
     i32.add
     local.set $1
    else
     local.get $0
     i32.const 4
     i32.add
     i32.load
     i32.const 2
     i32.add
     local.get $1
     i32.const 65535
     i32.and
     local.get $1
     i32.const 1
     i32.add
     local.tee $1
     i32.const 7
     i32.and
     i32.const 8
     i32.shl
     i32.or
     i32.const 16383
     i32.and
     i32.store16
    end
    local.get $0
    i32.load
    local.set $0
    br $while-continue|1
   end
  end
  i32.const 2048
  i32.const 0
  call $products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/chimera_jspy_bench/coremark_as/core_list_mergesort
 )
)
