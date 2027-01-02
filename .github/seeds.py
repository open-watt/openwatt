import sys
f,count=sys.argv[1:3]
s=open(f,encoding='utf8',newline='').read().replace('\r\n','\n')
head='unittest\n{\n    import urt.mem.page : Page, page_free_generation;\n'
assert s.count(head)==1 and s.count('    egress_scenarios(false);\n    egress_scenarios(true);\n')==1
s=s.replace('    egress_scenarios(false);\n    egress_scenarios(true);\n','')
s=s.replace(head,'''unittest
{
    import urt.io : writef_to, WriteTarget;
    import urt.rand : srand;
    foreach (ulong seed; 0 .. %s)
    {
        if (seed %% 500 == 0)
            writef_to!(WriteTarget.stderr, true)("EVIDENCE seeds from {0}", seed);
        srand(seed, 1);
        seeded_test();
    }
    writef_to!(WriteTarget.stderr, true)("EVIDENCE {0} seeds passed", %s);
    egress_scenarios(false);
    egress_scenarios(true);
}
version (unittest) void seeded_test()
'''%(count,count)+head[len('unittest\n'):])
open(f,'w',encoding='utf8',newline='\n').write(s)
