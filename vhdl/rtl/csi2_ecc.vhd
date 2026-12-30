-- -----------------------------------------------------------------------------
-- csi2_ecc
-- CSI-2 paket basligi ECC kontrolu (6 bit Hamming, CSI-2 v1.x).
--   header_in = {WC yuksek bayt, WC dusuk bayt, DI}
--   Tek bit hatayi duzeltir, iki bit hatayi bildirir. Kombinasyonel.
--   Dogrulama ornegi: 0x000021 -> ECC 0x12.
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity csi2_ecc is
    port (
        header_in     : in  std_logic_vector(23 downto 0);
        ecc_in        : in  std_logic_vector(7 downto 0);
        header_out    : out std_logic_vector(23 downto 0);   -- duzeltilmis baslik
        corrected     : out std_logic;   -- tek bit hata duzeltildi (veri ya da ECC bitinde)
        uncorrectable : out std_logic    -- birden fazla bit hata
    );
end entity;

architecture rtl of csi2_ecc is
    function calculate_ecc(header : std_logic_vector(23 downto 0)) return std_logic_vector is
        variable parity : std_logic_vector(5 downto 0);
        alias d : std_logic_vector(23 downto 0) is header;
    begin
        parity(0) := d(0) xor d(1) xor d(2) xor d(4) xor d(5) xor d(7) xor d(10) xor d(11) xor d(13) xor d(16) xor d(20) xor d(21) xor d(22) xor d(23);
        parity(1) := d(0) xor d(1) xor d(3) xor d(4) xor d(6) xor d(8) xor d(10) xor d(12) xor d(14) xor d(17) xor d(20) xor d(21) xor d(22) xor d(23);
        parity(2) := d(0) xor d(2) xor d(3) xor d(5) xor d(6) xor d(9) xor d(11) xor d(12) xor d(15) xor d(18) xor d(20) xor d(21) xor d(22);
        parity(3) := d(1) xor d(2) xor d(3) xor d(7) xor d(8) xor d(9) xor d(13) xor d(14) xor d(15) xor d(19) xor d(20) xor d(21) xor d(23);
        parity(4) := d(4) xor d(5) xor d(6) xor d(7) xor d(8) xor d(9) xor d(16) xor d(17) xor d(18) xor d(19) xor d(20) xor d(22) xor d(23);
        parity(5) := d(10) xor d(11) xor d(12) xor d(13) xor d(14) xor d(15) xor d(16) xor d(17) xor d(18) xor d(19) xor d(21) xor d(22) xor d(23);
        return parity;
    end function;
begin
    process(header_in, ecc_in)
        variable syndrome          : std_logic_vector(5 downto 0);
        variable flip_mask         : std_logic_vector(23 downto 0);
        variable data_bit_error    : std_logic;   -- sendrom bir veri bitini gosteriyor
        variable ecc_bit_error     : std_logic;   -- sendrom tek bir ECC bitini gosteriyor
        variable single_bit_header : std_logic_vector(23 downto 0);
    begin
        syndrome       := calculate_ecc(header_in) xor ecc_in(5 downto 0);
        flip_mask      := (others => '0');
        data_bit_error := '0';
        for bit_number in 0 to 23 loop
            single_bit_header := (others => '0');
            single_bit_header(bit_number) := '1';
            if syndrome = calculate_ecc(single_bit_header) then
                flip_mask(bit_number) := '1';
                data_bit_error        := '1';
            end if;
        end loop;
        ecc_bit_error := '0';
        if syndrome /= "000000" and (unsigned(syndrome) and (unsigned(syndrome) - 1)) = 0 then
            ecc_bit_error := '1';
        end if;
        header_out <= header_in xor flip_mask;
        corrected  <= data_bit_error or ecc_bit_error;
        if syndrome /= "000000" and data_bit_error = '0' and ecc_bit_error = '0' then
            uncorrectable <= '1';
        else
            uncorrectable <= '0';
        end if;
    end process;
end architecture;
