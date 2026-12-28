-- tb_mipi_train_rst: mipi_train_rst blogunun testi
library ieee;
use ieee.std_logic_1164.all;
entity tb_mipi_train_rst is end entity;
architecture sim of tb_mipi_train_rst is
    signal clk : std_logic := '0';
    signal rst_n, done, rn : std_logic := '0';
    signal err : natural := 0;
    signal fin : boolean := false;
    procedure chk(c : boolean; m : string; signal e : inout natural) is begin
        if c then report "OK    " & m; else report "HATA  " & m; e <= e + 1; end if;
    end procedure;
begin
    clk <= not clk after 5 ns when not fin;   -- 100 MHz RX_CLK_G
    dut : entity work.mipi_train_rst port map (rx_clk => clk, rst_n => rst_n, clk_train_done => done, train_reset_n => rn);
    process begin
        wait for 50 ns;
        chk(rn = '0', "reset suresince 0", err);
        rst_n <= '1'; wait until rising_edge(clk); wait for 1 ns;
        chk(rn = '0', "CLK_TRAIN_DONE = 0 iken 0", err);
        done <= '1'; wait for 1 ns;
        wait until rising_edge(clk); wait for 1 ns;
        chk(rn = '0', "rst_n birakildiktan hemen sonra henuz 0 (senkronizasyon)", err);
        for i in 1 to 3 loop wait until rising_edge(clk); end loop; wait for 1 ns;
        chk(rn = '1', "rst_n birakilip 3 saat sonra ve CLK_TRAIN_DONE = 1 iken 1", err);
        done <= '0'; wait for 1 ns;
        chk(rn = '0', "CLK_TRAIN_DONE dusunce hemen 0", err);
        done <= '1'; wait for 1 ns;
        chk(rn = '1', "CLK_TRAIN_DONE geri gelince 1", err);
        rst_n <= '0'; wait for 1 ns;
        chk(rn = '0', "rst_n = 0 olunca saat beklemeden 0", err);
        wait for 20 ns;
        if err = 0 then report "TB_MIPI_TRAIN_RST: GECTI"; else report "TB_MIPI_TRAIN_RST: BASARISIZ"; end if;
        fin <= true; wait;
    end process;
end architecture;
