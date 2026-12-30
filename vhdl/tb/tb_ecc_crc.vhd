-- ECC ve CRC birim testi
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;

entity tb_ecc_crc is end entity;

architecture sim of tb_ecc_crc is
    -- testbench'in kendi (bagimsiz) ECC/CRC kopyasi
    function ecc_calc(d : std_logic_vector(23 downto 0)) return std_logic_vector is
        variable p : std_logic_vector(5 downto 0);
    begin
        p(0) := d(0) xor d(1) xor d(2) xor d(4) xor d(5) xor d(7) xor d(10) xor d(11) xor d(13) xor d(16) xor d(20) xor d(21) xor d(22) xor d(23);
        p(1) := d(0) xor d(1) xor d(3) xor d(4) xor d(6) xor d(8) xor d(10) xor d(12) xor d(14) xor d(17) xor d(20) xor d(21) xor d(22) xor d(23);
        p(2) := d(0) xor d(2) xor d(3) xor d(5) xor d(6) xor d(9) xor d(11) xor d(12) xor d(15) xor d(18) xor d(20) xor d(21) xor d(22);
        p(3) := d(1) xor d(2) xor d(3) xor d(7) xor d(8) xor d(9) xor d(13) xor d(14) xor d(15) xor d(19) xor d(20) xor d(21) xor d(23);
        p(4) := d(4) xor d(5) xor d(6) xor d(7) xor d(8) xor d(9) xor d(16) xor d(17) xor d(18) xor d(19) xor d(20) xor d(22) xor d(23);
        p(5) := d(10) xor d(11) xor d(12) xor d(13) xor d(14) xor d(15) xor d(16) xor d(17) xor d(18) xor d(19) xor d(21) xor d(22) xor d(23);
        return p;
    end function;

    function crc16_byte(c : std_logic_vector(15 downto 0); b : std_logic_vector(7 downto 0)) return std_logic_vector is
        variable t  : std_logic_vector(15 downto 0) := c;
        variable fb : std_logic;
    begin
        for i in 0 to 7 loop
            fb := b(i) xor t(0);
            t  := '0' & t(15 downto 1);
            if fb = '1' then t := t xor x"8408"; end if;
        end loop;
        return t;
    end function;
    signal d, dfix : std_logic_vector(23 downto 0) := (others => '0');
    signal e       : std_logic_vector(7 downto 0) := (others => '0');
    signal corr, bad : std_logic;
    type bytes_t is array (natural range <>) of std_logic_vector(7 downto 0);
    constant V1 : bytes_t := (x"FF",x"00",x"00",x"02",x"B9",x"DC",x"F3",x"72",x"BB",x"D4",x"B8",x"5A",
                              x"C8",x"75",x"C2",x"7C",x"81",x"F8",x"05",x"DF",x"FF",x"00",x"00",x"01");
    constant V2 : bytes_t := (x"FF",x"00",x"00",x"00",x"1E",x"F0",x"1E",x"C7",x"4F",x"82",x"78",x"C5",
                              x"82",x"E0",x"8C",x"70",x"D2",x"3C",x"78",x"E9",x"FF",x"00",x"00",x"01");
begin
    dut : entity work.csi2_ecc port map (header_in => d, ecc_in => e, header_out => dfix, corrected => corr, uncorrectable => bad);

    process
        variable errs : natural := 0;
        variable s1, s2 : positive := 7;
        variable rnd : real;
        variable dv : std_logic_vector(23 downto 0);
        variable ev : std_logic_vector(7 downto 0);
        variable c : std_logic_vector(15 downto 0);
    begin
        -- 1) bilinen vektor: 0x000021 -> 0x12
        d <= x"000021"; e <= x"12"; wait for 1 ns;
        if corr = '1' or bad = '1' then errs := errs + 1; report "HATA: 0x000021/0x12 temiz olmali"; end if;
        if ecc_calc(x"000021") /= "010010" then errs := errs + 1; report "HATA: ecc_calc(0x000021)"; end if;
        -- 2) rastgele basliklarda tek bit duzeltme, cift bit tespit
        for j in 0 to 199 loop
            uniform(s1, s2, rnd);
            dv := std_logic_vector(to_unsigned(integer(rnd * 16777215.0), 24));
            ev := "00" & ecc_calc(dv);
            d <= dv; e <= ev; wait for 1 ns;
            if corr = '1' or bad = '1' then errs := errs + 1; report "HATA: temiz baslik hatali goruldu"; end if;
            for i in 0 to 23 loop
                d <= dv; d(i) <= not dv(i); wait for 1 ns;
                if corr /= '1' or bad /= '0' or dfix /= dv then errs := errs + 1; report "HATA: bit " & integer'image(i) & " duzeltilmedi"; end if;
            end loop;
            d <= dv xor x"000101"; wait for 1 ns;
            if bad /= '1' then errs := errs + 1; report "HATA: cift bit tespit edilmedi"; end if;
        end loop;
        -- 3) CRC: CSI-2 spesifikasyon ornekleri
        c := x"FFFF"; for i in V1'range loop c := crc16_byte(c, V1(i)); end loop;
        if c /= x"00F0" then errs := errs + 1; report "HATA: CRC1 " & to_hstring(c); end if;
        c := x"FFFF"; for i in V2'range loop c := crc16_byte(c, V2(i)); end loop;
        if c /= x"E569" then errs := errs + 1; report "HATA: CRC2 " & to_hstring(c); end if;
        if errs = 0 then report "TB_ECC_CRC: GECTI"; else report "TB_ECC_CRC: " & integer'image(errs) & " HATA"; end if;
        std.env.finish;
    end process;
end architecture;
