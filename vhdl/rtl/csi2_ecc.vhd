-- -----------------------------------------------------------------------------
-- csi2_ecc
-- CSI-2 paket basligi ECC kontrolu: data_in = {WC_hi, WC_lo, DI}.
-- Tek bit hatayi duzeltir, iki bit hatayi tespit eder. Kombinasyonel.
-- Dogrulama: 0x000021 -> ECC 0x12.
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity csi2_ecc is
    port (
        data_in       : in  std_logic_vector(23 downto 0);
        ecc_in        : in  std_logic_vector(7 downto 0);
        data_out      : out std_logic_vector(23 downto 0);
        corrected     : out std_logic;   -- tek bit hata duzeltildi (veri veya ECC bitinde)
        uncorrectable : out std_logic    -- birden fazla bit hata
    );
end entity;

architecture rtl of csi2_ecc is
    -- 6 bit Hamming ECC (CSI-2 v1.x)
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
begin
    process(data_in, ecc_in)
        variable syn     : std_logic_vector(5 downto 0);
        variable flip    : std_logic_vector(23 downto 0);
        variable hit     : std_logic;
        variable onehot  : std_logic;
        variable oh      : std_logic_vector(23 downto 0);
    begin
        syn  := ecc_calc(data_in) xor ecc_in(5 downto 0);
        flip := (others => '0');
        hit  := '0';
        for i in 0 to 23 loop
            oh := (others => '0'); oh(i) := '1';
            if syn = ecc_calc(oh) then flip(i) := '1'; hit := '1'; end if;
        end loop;
        onehot := '0';
        if syn /= "000000" and (unsigned(syn) and (unsigned(syn) - 1)) = 0 then onehot := '1'; end if;
        data_out      <= data_in xor flip;
        corrected     <= hit or onehot;
        if syn /= "000000" and hit = '0' and onehot = '0' then uncorrectable <= '1'; else uncorrectable <= '0'; end if;
    end process;
end architecture;
