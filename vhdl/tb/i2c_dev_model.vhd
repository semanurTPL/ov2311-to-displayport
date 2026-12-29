-- -----------------------------------------------------------------------------
-- i2c_dev_model: I2C cip benzetim modeli (8 bit register adresi, otomatik artis).
--   DEV = 0: SN65DPHY440 (adres 0x6C). DEVICE_ID 0x00..0x07 = 0x44 0x50 0x48 0x59
--            0x31 0x30 0x30 0x20 ("DPHY100 "), DEVICE_REV 0x08 = 0x01. RSTN = 0 iken register'lar
--            sifirlanir ve hat cevap vermez; ready = RSTN = 1.
--   DEV = 1: DS100BR111 (adres 0x5B, RSTN yok: rstn = '1' baglayin). 0x51 = 0x67.
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity i2c_dev_model is
    generic ( DEV : natural := 0; ADDR : std_logic_vector(6 downto 0) := "1101100" );
    port (
        scl, rstn : in    std_logic;
        sda       : inout std_logic;
        ready     : out   std_logic;               -- RSTN birakilmis (retimer calisiyor)
        nwrites   : out   natural;
        regs_o    : out   std_logic_vector(2047 downto 0)   -- register a = regs_o(8a+7 downto 8a)
    );
end entity;

architecture sim of i2c_dev_model is
    type regs_t is array (0 to 255) of std_logic_vector(7 downto 0);
    signal s_low : std_logic := '0';
    signal regs  : regs_t := (others => x"00");
begin
    sda   <= '0' when s_low = '1' else 'Z';
    ready <= '1' when to_x01(rstn) = '1' else '0';
    g_o : for a in 0 to 255 generate regs_o(8 * a + 7 downto 8 * a) <= regs(a); end generate;

    process
        variable in_tx, rw, addr_ok : boolean := false;
        variable nbit, nbyte, nw : natural := 0;
        variable shr : std_logic_vector(7 downto 0) := (others => '0');
        variable ptr : natural range 0 to 255 := 0;
        impure function rd(a : natural) return std_logic_vector is
            type id_t is array (0 to 8) of std_logic_vector(7 downto 0);
            constant ID : id_t := (x"44", x"50", x"48", x"59", x"31", x"30", x"30", x"20", x"01");
        begin
            if DEV = 0 and a <= 8 then return ID(a);
            elsif DEV = 1 and a = 16#51# then return x"67";
            else return regs(a); end if;
        end function;
    begin
        wait on scl, sda, rstn;
        if to_x01(rstn) /= '1' then
            in_tx := false; s_low <= '0'; regs <= (others => x"00"); nw := 0; nwrites <= 0;
        elsif sda'event and to_x01(sda) = '0' and to_x01(scl) = '1' then
            in_tx := true; nbit := 0; nbyte := 0;
        elsif sda'event and to_x01(sda) = '1' and to_x01(scl) = '1' then
            in_tx := false;
        elsif scl'event and to_x01(scl) = '1' and in_tx then
            if nbit < 8 and not (nbyte > 0 and rw) then shr := shr(6 downto 0) & to_x01(sda); end if;
            nbit := nbit + 1;
        elsif scl'event and to_x01(scl) = '0' and in_tx then
            if nbit = 8 then
                if nbyte = 0 then
                    rw := shr(0) = '1'; addr_ok := shr(7 downto 1) = ADDR;
                elsif not rw and addr_ok then
                    if nbyte = 1 then ptr := to_integer(unsigned(shr));
                    else
                        regs(ptr) <= shr; nw := nw + 1; nwrites <= nw;
                        ptr := (ptr + 1) mod 256;
                    end if;
                end if;
                nbyte := nbyte + 1;
                if not (rw and nbyte > 1) and addr_ok then s_low <= '1' after 300 ns; else s_low <= '0' after 300 ns; end if;
            elsif nbit = 9 then
                nbit := 0;
                if rw and nbyte = 1 and addr_ok then shr := rd(ptr); s_low <= not shr(7) after 300 ns;
                else s_low <= '0' after 300 ns; end if;
            elsif rw and nbyte >= 1 and nbit < 8 and addr_ok then
                s_low <= not shr(7 - nbit) after 300 ns;
            end if;
        end if;
    end process;
end architecture;
