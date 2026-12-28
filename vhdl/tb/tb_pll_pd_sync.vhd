-- tb_pll_pd_sync: pll_pd_sync blogunun testi
library ieee;
use ieee.std_logic_1164.all;
entity tb_pll_pd_sync is end entity;
architecture sim of tb_pll_pd_sync is
    signal clk : std_logic := '0';
    signal done, pd_n : std_logic := '0';
    signal err : natural := 0;
    signal fin : boolean := false;
    procedure chk(c : boolean; m : string; signal e : inout natural) is begin
        if c then report "OK    " & m; else report "HATA  " & m; e <= e + 1; end if;
    end procedure;
begin
    clk <= not clk after 10 ns when not fin;   -- 50 MHz
    dut : entity work.pll_pd_sync port map (clk => clk, device_init_done => done, pll_powerdown_n => pd_n);
    process begin
        wait for 55 ns;
        chk(pd_n = '0', "DEVICE_INIT_DONE = 0 iken PLL kapali", err);
        done <= '1'; wait until rising_edge(clk); wait for 1 ns;
        chk(pd_n = '0', "1 kenar sonra henuz 0", err);
        wait until rising_edge(clk); wait for 1 ns;
        chk(pd_n = '1', "2 kenar sonra 1 (PLL calisir)", err);
        wait for 3 ns; done <= '0'; wait for 1 ns;
        chk(pd_n = '0', "DEVICE_INIT_DONE dusunce saat beklemeden 0", err);
        if err = 0 then report "TB_PLL_PD_SYNC: GECTI"; else report "TB_PLL_PD_SYNC: BASARISIZ"; end if;
        fin <= true; wait;
    end process;
end architecture;
