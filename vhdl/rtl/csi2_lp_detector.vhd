-- -----------------------------------------------------------------------------
-- csi2_lp_detector
-- D-PHY veri hattinin LP (low power) durumunu izler ve HS (high speed) paketin
-- ne zaman basladigini / bittigini bildirir.
-- PolarFire IOD her hat icin yalniz Dn tarafinin LP seviyesini verir (LP_DATA_N):
--   LP-11 (Dn=1) -> LP-01 (Dn=1) -> LP-00 (Dn=0) : HS basladi (start_of_transmission)
--   HS sirasinda Dn ~0.2 V oldugu icin LVCMOS12 alicisi 0 okur.
--   HS iken Dn tekrar 1 (LP-11)                  : HS bitti (end_of_transmission)
-- lp_data_n asenkrondur: 2 flopla senkronlanir, 2 ardisik ayni ornek beklenir.
--
-- Akis (FSM):
--   STATE_WAIT_FOR_STOP -> (Dn = 1) -> STATE_STOP -> (Dn = 0) -> STATE_HIGH_SPEED
--   STATE_HIGH_SPEED -> (Dn = 1) -> STATE_STOP
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;

entity csi2_lp_detector is
    port (
        clk                   : in  std_logic;   -- bayt saati (RX_CLK_G)
        reset                 : in  std_logic;   -- senkron, aktif yuksek
        lp_data_n             : in  std_logic;   -- IOD LP_DATA_N
        hs_active             : out std_logic;   -- 1 = hat HS veri tasiyor
        start_of_transmission : out std_logic;   -- 1 saatlik darbe
        end_of_transmission   : out std_logic    -- 1 saatlik darbe
    );
end entity;

architecture rtl of csi2_lp_detector is
    type state_type is (STATE_WAIT_FOR_STOP, STATE_STOP, STATE_HIGH_SPEED);
    signal state             : state_type := STATE_WAIT_FOR_STOP;
    signal lp_sync_chain     : std_logic_vector(2 downto 0) := "111";
    signal hs_active_register : std_logic := '0';
begin
    hs_active <= hs_active_register;

    process(clk)
        variable line_is_high : boolean;   -- son iki ornek 1 (LP-11)
        variable line_is_low  : boolean;   -- son iki ornek 0 (LP-00 ya da HS)
    begin
        if rising_edge(clk) then
            lp_sync_chain <= lp_sync_chain(1 downto 0) & lp_data_n;
            line_is_high := lp_sync_chain(2) = '1' and lp_sync_chain(1) = '1';
            line_is_low  := lp_sync_chain(2) = '0' and lp_sync_chain(1) = '0';
            start_of_transmission <= '0';
            end_of_transmission   <= '0';
            if reset = '1' then
                state              <= STATE_WAIT_FOR_STOP;
                hs_active_register <= '0';
            else
                case state is
                    when STATE_WAIT_FOR_STOP =>        -- once LP-11 (durma) gorulmeli
                        if line_is_high then
                            state <= STATE_STOP;
                        end if;

                    when STATE_STOP =>
                        if line_is_low then
                            state                 <= STATE_HIGH_SPEED;
                            hs_active_register    <= '1';
                            start_of_transmission <= '1';
                        end if;

                    when STATE_HIGH_SPEED =>
                        if line_is_high then
                            state               <= STATE_STOP;
                            hs_active_register  <= '0';
                            end_of_transmission <= '1';
                        end if;
                end case;
            end if;
        end if;
    end process;
end architecture;
