import javafx.application.Platform;
import javafx.geometry.Bounds;
import javafx.stage.Stage;
import vm.computer.Machine;

/**
 * 自动开机入口：继承 vm.Main，在 GUI 起来后把每台机器的电源按钮按下去。
 *
 * 为什么不用改 jar：
 *   vm.computer.Machine.list 是 public static ArrayList<Machine>
 *   Machine.powerButton     是 public ToggleButton
 * 所以从外部直接 fire() 就行，不需要反编译重打包。
 *
 * 运行：
 *   java --module-path /tmp/jfx \
 *        --add-modules javafx.controls,javafx.fxml,javafx.graphics,javafx.media \
 *        -cp OpenComputersVM_patched.jar:autopower \
 *        AutoPower [--delay 秒]
 */
public class AutoPower extends vm.Main {

    private static double delaySeconds = 3.0;
    private static int onlyMachine = -1;

    @Override
    public void start(Stage stage) {
        super.start(stage);
        System.out.println("[autopower] super.start() 完成");

        // 机器是在 start() 里创建的，但 JavaFX 布局要下一帧才生效；
        // 延时到布局完成后再 fire，避免 NPE / 无效点击。
        new Thread(() -> {
            try {
                Thread.sleep((long) (delaySeconds * 1000));
            } catch (InterruptedException ignored) {
            }
            Platform.runLater(AutoPower::powerOnAll);
        }, "autopower").start();
    }

    private static void powerOnAll() {
        System.out.println("[autopower] Machine.list 大小 = " + Machine.list.size());
        for (int i = 0; i < Machine.list.size(); i++) {
            Machine m = Machine.list.get(i);
            System.out.println("[autopower] M" + i
                    + " powerButton=" + (m.powerButton == null ? "null"
                        : (m.powerButton.isSelected() ? "ON" : "OFF")));
            if (m.powerButton == null) {
                continue;
            }
            // 给每台机器的窗口一个可识别标题，测试脚本才能精确找到窗口
            // （默认所有窗口都叫 AutoPower，且有 "New virtual machine" 面板混在一起）
            try {
                javafx.stage.Window win = m.powerButton.getScene().getWindow();
                if (win instanceof javafx.stage.Stage) {
                    ((javafx.stage.Stage) win).setTitle("OCVM-M" + i);
                    System.out.println("[autopower] M" + i + " 标题已设为 OCVM-M" + i);
                }
            } catch (Throwable t) {
                System.out.println("[autopower] M" + i + " 设标题失败: " + t);
            }
            // 打印屏幕坐标，给 xdotool 用（也便于人工核对）
            try {
                Bounds b = m.powerButton.localToScreen(m.powerButton.getBoundsInLocal());
                System.out.println("[autopower] M" + i + " 电源按钮屏幕坐标 = " + b);
            } catch (Exception e) {
                System.out.println("[autopower] M" + i + " 取坐标失败: " + e);
            }
            // 实测：powerButton.fire() 只改了 ToggleButton 的视觉状态，
            // 机器并不启动（Temporary 目录仍然空、日志里没有
            // "Loading EEPROM"）。事件接线大概率挂在鼠标事件上。
            // boot() 是 public 且守卫只有 `if (started) return`，直接调它。
            if (onlyMachine >= 0 && onlyMachine != i) {
                System.out.println("[autopower] M" + i + " 跳过（--only " + onlyMachine + "）");
                continue;
            }
            System.out.println("[autopower] M" + i + " 调用 boot()");
            try {
                m.boot();
                System.out.println("[autopower] M" + i + " boot() 返回");
            } catch (Throwable t) {
                System.out.println("[autopower] M" + i + " boot() 抛异常: " + t);
                t.printStackTrace();
            }
            m.powerButton.setSelected(true);
        }
    }

    public static void main(String[] args) {
        for (int i = 0; i < args.length; i++) {
            if ("--delay".equals(args[i]) && i + 1 < args.length) {
                delaySeconds = Double.parseDouble(args[i + 1]);
            } else if ("--only".equals(args[i]) && i + 1 < args.length) {
                onlyMachine = Integer.parseInt(args[i + 1]);
            }
        }
        launch(args);
    }
}
