// A node of JInterface for `make test-java`: sends back what it gets.
import com.ericsson.otp.erlang.*;
public class Echo { public static void main(String[] a) throws Exception {
  OtpNode n = new OtpNode("java@127.0.0.1", "kylix"); OtpMbox m = n.createMbox("echo"); 
  while (true) { OtpErlangObject o = m.receive(); OtpErlangTuple t = (OtpErlangTuple) o;
    m.send((OtpErlangPid) t.elementAt(0), new OtpErlangTuple(new OtpErlangObject[]{m.self(), t.elementAt(1)})); } } }
