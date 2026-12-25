-- -----------------------------------------------------------------------------
-- csi2_lp_detector
-- D-PHY veri hattinin LP durumunu izler. PolarFire IOD (MIPI25 + "low-power
-- escape" secenegi) her hat icin yalniz Dn tarafinin LP seviyesini verir
-- (LP_DATA_N). Bu yuzden tek giris kullanilir:
--   LP-11 (Dn=1) -> LP-01 (Dn=1) -> LP-00 (Dn=0)  => hs_active = 1, sot darbesi
--   HS sirasinda Dn ~0.2 V oldugu icin LVCMOS12 alicisi 0 okur.
--   hs_active iken Dn tekrar 1 (LP-11)            => hs_active = 0, eot darbesi
-- lp_n asenkrondur; 2 flop ile senkronlanir, 2 ardisik ornekle filtrelenir.
-- (OV2311 surekli akista escape/ULPS kullanmaz.)
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;

entity csi2_lp_detector is
    port (
        clk       : in  std_logic;   -- bayt saati (RX_CLK_G)
        rst       : in  std_logic;   -- senkron, aktif yuksek
        lp_n      : in  std_logic;   -- IOD LP_DATA_N (Dn hattinin LP seviyesi)
        hs_active : out std_logic;
        sot       : out std_logic;
        eot       : out std_logic
    );
end entity;

architecture rtl of csi2_lp_detector is
    type st_t is (S_WAIT1, S_STOP, S_HS);
    signal st     : st_t := S_WAIT1;
    signal n_sync : std_logic_vector(2 downto 0) := "111";
    signal hs_r   : std_logic := '0';
begin
    hs_active <= hs_r;
    process(clk)
        variable one, zero : boolean;
    begin
        if rising_edge(clk) then
            n_sync <= n_sync(1 downto 0) & lp_n;
            one  := n_sync(2) = '1' and n_sync(1) = '1';
            zero := n_sync(2) = '0' and n_sync(1) = '0';
            sot <= '0';
            eot <= '0';
            if rst = '1' then
                st   <= S_WAIT1;
                hs_r <= '0';
            else
                case st is
                    when S_WAIT1 =>                 -- once LP-11 (durma) gorulmeli
                        if one then st <= S_STOP; end if;
                    when S_STOP =>
                        if zero then st <= S_HS; hs_r <= '1'; sot <= '1'; end if;
                    when S_HS =>
                        if one then st <= S_STOP; hs_r <= '0'; eot <= '1'; end if;
                end case;
            end if;
        end if;
    end process;
end architecture;
